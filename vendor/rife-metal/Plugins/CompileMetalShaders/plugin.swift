// Derived from cinemore/rife-metal CompileMetalShaders, Apache-2.0.
// Original license: vendor/rife-metal/LICENSE.
import PackagePlugin
import Foundation

@main
struct CompileMetalShaders: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
        guard let target = target as? SourceModuleTarget else { return [] }

        // Discover .metal files under the target's Shaders/ directory directly.
        // Shader files are either excluded or copied verbatim as runtime fallback
        // resources. Discover them here so Xcode does not independently MetalLink
        // the same sources and collide with the plugin output.
        let shadersDir = target.directory.appending("Shaders")
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: shadersDir.string)) ?? []
        let metalFiles = entries
            .filter { $0.hasSuffix(".metal") }
            .map { shadersDir.appending($0) }
        guard !metalFiles.isEmpty else { return [] }

        let outputDir = context.pluginWorkDirectory.appending("MetalLib")
        let moduleCacheDir = context.pluginWorkDirectory.appending("MetalModuleCache")
        let airFiles = metalFiles.map { metal -> Path in
            outputDir.appending(metal.stem + ".air")
        }
        let metallibPath = outputDir.appending("default.metallib")

        // Verify `xcrun metal` is actually runnable (Xcode 26/27 XcodeDefault.../metal stub fails if MetalToolchain cryptex isn't resolved via xcrun)
        if xcrunCanExecuteMetal() {
            let xcrunPath = Path("/usr/bin/xcrun")
            let minOS = ProcessInfo.processInfo.environment["MACOSX_DEPLOYMENT_TARGET"] ?? "14.0"
            var commands: [Command] = []

            for (metal, air) in zip(metalFiles, airFiles) {
                commands.append(.buildCommand(
                    displayName: "Compile \(metal.lastComponent)",
                    executable: xcrunPath,
                    arguments: [
                        "metal",
                        "-c",
                        "-mmacos-version-min=\(minOS)",
                        "-fmodules-cache-path=\(moduleCacheDir.string)",
                        metal.string,
                        "-o", air.string,
                    ],
                    inputFiles: [metal],
                    outputFiles: [air]
                ))
            }

            commands.append(.buildCommand(
                displayName: "Link default.metallib",
                executable: xcrunPath,
                arguments: ["metallib"] + airFiles.map { $0.string } + ["-o", metallibPath.string],
                inputFiles: airFiles,
                outputFiles: [metallibPath]
            ))

            return commands
        }

        let prebuilt = shadersDir.appending("default.metallib.prebuilt")
        guard FileManager.default.fileExists(atPath: prebuilt.string) else {
            throw PluginError.toolNotFound("metallib")
        }
        return [
            .buildCommand(
                displayName: "Copy prebuilt default.metallib",
                executable: Path("/bin/cp"),
                arguments: ["-f", prebuilt.string, metallibPath.string],
                inputFiles: [prebuilt],
                outputFiles: [metallibPath]
            )
        ]
    }

    private func xcrunCanExecuteMetal() -> Bool {
        for tool in ["metal", "metallib"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = [tool, "--version"]
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            if process.terminationStatus != 0 { return false }
        }
        return true
    }

    enum PluginError: Error {
        case toolNotFound(String)
    }
}
