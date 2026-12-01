"""Shared audited SPAN construction for conversion and layer diagnostics."""
import copy
import hashlib
from pathlib import Path
import sys
import torch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT/'vendor/span'))
from span_arch import SPAN, Conv3XC

CHECKPOINT_SHA256 = '561fd5cf419a23d4de1231ce258180f61aee4aa8caa1aaaa783769c7301847bc'

LIVEACTION_SHA256 = "8b166c75831ea7f694d9058ee9c8df8148af8cc1d2b57e69e6581b15cab572f7"

def load_fused(checkpoint, variant="official"):
    if variant not in {"official", "liveaction"}:
        raise ValueError("Unknown SPAN variant")
    expected = LIVEACTION_SHA256 if variant == "liveaction" else CHECKPOINT_SHA256
    if hashlib.sha256(Path(checkpoint).read_bytes()).hexdigest() != expected:
        raise ValueError('Unrecognized checkpoint checksum')
    # neosr LiveAction uses RGB [0,1] without mean subtraction. The reviewed
    # topology is otherwise identical, including in-place SiLU feature reuse.
    original = SPAN(3, 3, feature_channels=48, upscale=2,
                    **({'img_range':1.0, 'rgb_mean':(0.,0.,0.)} if variant == 'liveaction' else {})).eval()
    if variant == 'liveaction':
        original.register_buffer('no_norm', torch.zeros(1))
    state = torch.load(checkpoint, map_location='cpu', weights_only=True)[
        'params' if variant == 'liveaction' else 'params_ema']
    if variant == 'liveaction' and ('no_norm' not in state or not torch.equal(state['no_norm'], torch.zeros(1))):
        raise ValueError('Expected no-normalization checkpoint')
    if any(not torch.isfinite(v).all() for v in state.values()):
        raise ValueError('Nonfinite weights')
    original.load_state_dict(state, strict=True)
    fused = copy.deepcopy(original)
    def visit(parent):
        for name, child in list(parent.named_children()):
            if isinstance(child, Conv3XC):
                child.update_params()
                setattr(parent, name, copy.deepcopy(child.eval_conv))
            else:
                visit(child)
    visit(fused)
    generator = torch.Generator().manual_seed(24)
    with torch.inference_mode():
        test = torch.rand(1, 3, 17, 19, generator=generator)
        error = (original(test)-fused(test)).abs().max().item()
    if error > 1e-5:
        raise ValueError(f'Convolution fusion mismatch: {error}')
    return fused, error

class ImageModel(torch.nn.Module):
    def __init__(self, network):
        super().__init__(); self.network = network
    def forward(self, pixels):
        # The official output is already RGB [0,1], despite its internal 255 range.
        return torch.clamp(self.network(pixels/255.0), 0, 1)*255.0

def compute_precision(ct, name):
    if name == 'fp32':
        return ct.precision.FLOAT32
    if name == 'fp16':
        return ct.precision.FLOAT16
    if name == 'mixed-attention':
        # Convolutions may use FP16; preserve cancellation-sensitive attention,
        # residual arithmetic and nonlinearities in FP32. Still requires parity.
        return ct.transform.FP16ComputePrecision(
            op_selector=lambda op: op.op_type in {'conv', 'concat', 'reshape', 'transpose', 'depth_to_space'})
    raise ValueError('Unknown precision profile')

def check_toolchain(torch, ct):
    if torch.__version__.split('+')[0] != '2.7.0' or ct.__version__ != '9.0':
        raise ValueError('Use the pinned torch 2.7.0 / coremltools 9.0 conversion environment; see native/SPANCoreML/requirements-conversion.txt')

def parity_cases(width, height, image_path=None):
    import numpy as np
    from PIL import Image
    cases = {'constant':np.full((height,width,3),128,dtype=np.uint8)}
    ramp = np.broadcast_to(np.linspace(0,255,width,dtype=np.uint8)[None,:,None],(height,width,3)).copy()
    cases['ramp'] = ramp
    cases['noise'] = np.random.default_rng(24).integers(0,256,(height,width,3),dtype=np.uint8)
    if image_path:
        with Image.open(image_path) as image:
            if image.size != (width,height) or image.mode != 'RGB':
                raise ValueError('Parity image must be RGB8 at the exact input dimensions')
            cases['real_image'] = np.asarray(image).copy()
    return cases

class TailFusedSPAN(torch.nn.Module):
    """Fold conv_2 -> its 1x1 projection; reduce final concatenation 192 -> 144.

    No padding-bias correction is needed: the outer projection is 1x1.
    Keep this opt-in until target-device parity and timing pass.
    """
    def __init__(self, network):
        super().__init__()
        self.stem = copy.deepcopy(network.conv_1)
        self.blocks = torch.nn.ModuleList([copy.deepcopy(getattr(network, f'block_{i}')) for i in range(1, 7)])
        self.register_buffer('mean', network.mean.clone())
        self.img_range = network.img_range
        self.upsampler = copy.deepcopy(network.upsampler)
        projection = network.conv_cat
        channels = network.conv_2.out_channels
        self.tail = copy.deepcopy(network.conv_2)
        self.skip = torch.nn.Conv2d(channels*3, channels, 1)
        with torch.no_grad():
            w = projection.weight[:, channels:2*channels, 0, 0]
            self.tail.weight.copy_(torch.einsum('oi,ijhw->ojhw', w, network.conv_2.weight))
            self.tail.bias.copy_(w @ network.conv_2.bias)
            self.skip.weight.copy_(torch.cat([projection.weight[:, :channels], projection.weight[:, 2*channels:]], dim=1))
            self.skip.bias.copy_(projection.bias)

    def forward(self, x):
        stem = self.stem((x-self.mean)*self.img_range)
        first, _, _ = self.blocks[0](stem)
        out = first
        for block in self.blocks[1:]:
            out, feature, _ = block(out)
        return self.upsampler(self.tail(out) + self.skip(torch.cat([stem, first, feature], dim=1)))


def optimize_tail(network):
    optimized = TailFusedSPAN(network).eval()
    generator = torch.Generator().manual_seed(25)
    errors = []
    with torch.inference_mode():
        for height, width in [(17,19), (32,32)]:
            for pixels in [torch.rand(1,3,height,width,generator=generator), torch.ones(1,3,height,width), torch.zeros(1,3,height,width)]:
                errors.append((network(pixels)-optimized(pixels)).abs().max().item())
    error = max(errors)
    if not error < 1e-4:
        raise ValueError(f'Tail fusion mismatch: {error}')
    return optimized, error
