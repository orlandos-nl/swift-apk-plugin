import Foundation
import ArgumentParser

struct PluginError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
    init(_ message: String) { self.message = message }
}


@main
struct ApktoolPlugin: AsyncParsableCommand {
    @Option(name: .shortAndLong, help: "Build configuration (debug/release)")
    var configuration: String = "debug"

    @Option(name: .long, help: "Target ABI (arm64-v8a/armeabi-v7a/x86_64)")
    var abi: String = "arm64-v8a"

    @Option(name: .long, help: "Minimum API level (e.g. 21)")
    var apiLevel: Int = 29

    @Option(name: .long, help: "Target SDK version (e.g. 30)")
    var targetSdk: Int = 36

    @Option(name: .long, help: "Product name to build")
    var product: String?

    @Argument
    var output: String

    @Flag
    var install: Bool = false

    nonisolated func run() async throws {
        let packageDir = URL(filePath: FileManager.default.currentDirectoryPath)
        let outputDir = packageDir.appendingPathComponent(".build-apk")
        let fm = FileManager.default

        // Clean and recreate output directory
        if fm.fileExists(atPath: outputDir.path) {
            try fm.removeItem(at: outputDir)
        }
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        
        // Locate Android SDK tools
        let androidHome = try findAndroidHome()
        let buildToolsDir = try findBuildToolsDir(androidHome: androidHome)
        let platformJar = androidHome
            .appendingPathComponent("platforms")
            .appendingPathComponent("android-\(targetSdk)")
            .appendingPathComponent("android.jar")

        let aapt2 = buildToolsDir.appendingPathComponent("aapt2").path
        let zipalign = buildToolsDir.appendingPathComponent("zipalign").path
        let apksigner = buildToolsDir.appendingPathComponent("apksigner").path

        for (path, name) in [(aapt2, "aapt2"), (zipalign, "zipalign"), (apksigner, "apksigner")] {
            guard fm.fileExists(atPath: path) else {
                throw PluginError("\(name) not found at \(path)")
            }
        }
        guard fm.fileExists(atPath: platformJar.path) else {
            throw PluginError(
                "Android platform not found at \(platformJar.path). "
                + "Install it with: sdkmanager \"platforms;android-\(targetSdk)\""
            )
        }

        // ── Step 1: Build Swift for Android ──────────────────────────────
        let triple = try swiftTriple(for: abi)
        let sdk = "\(triple)\(apiLevel)"
        let androidBuildPath = packageDir.appendingPathComponent(".build-android").path

        print("[1/6] Building Swift for \(abi) (\(configuration))...")
        var arguments = ["swift", "build"]

        if let productName = product {
            arguments += ["--product", productName]
        }
        try exec(
            arguments + [
                "--swift-sdk", sdk,
                "-c", configuration,
                "--scratch-path", androidBuildPath,
                "--static-swift-stdlib"
            ],
            at: packageDir
        )

        let soDir = URL(fileURLWithPath: androidBuildPath)
            .appendingPathComponent(sdk)
            .appendingPathComponent(configuration)

        // ── Step 2: Compile Android resources ────────────────────────────
        let resDir = packageDir.appendingPathComponent("res")
        let compiledRes = outputDir.appendingPathComponent("compiled_resources.zip")

        print("[2/6] Compiling resources...")
        try exec(
            [aapt2, "compile",
             "--dir", resDir.path,
             "-o", compiledRes.path],
            at: packageDir
        )

        // ── Step 3: Link APK ─────────────────────────────────────────────
        let manifest = packageDir.appendingPathComponent("AndroidManifest.xml")
        let baseApk = outputDir.appendingPathComponent("base.apk")

        print("[3/6] Linking APK...")
        try exec(
            [aapt2, "link",
             "-o", baseApk.path,
             "-I", platformJar.path,
             "--manifest", manifest.path,
             "--min-sdk-version", "\(apiLevel)",
             "--target-sdk-version", "\(targetSdk)",
             compiledRes.path],
            at: packageDir
        )

        // ── Step 4: Add native libraries ─────────────────────────────────
        let stagingDir = outputDir.appendingPathComponent("staging")
        let libDir = stagingDir
            .appendingPathComponent("lib")
            .appendingPathComponent(abi)
        try fm.createDirectory(at: libDir, withIntermediateDirectories: true)

        // Copy .so files from Swift build output
        let soFiles = try fm.contentsOfDirectory(atPath: soDir.path)
            .filter { $0.hasSuffix(".so") }
        for file in soFiles {
            try fm.copyItem(
                at: soDir.appendingPathComponent(file),
                to: libDir.appendingPathComponent(file)
            )
        }

        // Copy Swift runtime .so files from the Swift Android SDK
        if let runtimeDir = findSwiftRuntimeDir(triple: triple) {
            let runtimeFiles = try fm.contentsOfDirectory(atPath: runtimeDir.path)
                .filter { $0.hasSuffix(".so") }
            for file in runtimeFiles {
                let dest = libDir.appendingPathComponent(file)
                if !fm.fileExists(atPath: dest.path) {
                    try fm.copyItem(
                        at: runtimeDir.appendingPathComponent(file),
                        to: dest
                    )
                }
            }
        } else {
            print("  Warning: Swift runtime libraries not found in Swift SDK; APK may not run correctly")
        }

        // Copy libc++_shared.so from the Swift Android SDK
        if let libcppPath = findLibCppShared(triple: triple) {
            let dest = libDir.appendingPathComponent("libc++_shared.so")
            if !fm.fileExists(atPath: dest.path) {
                try fm.copyItem(
                    at: URL(fileURLWithPath: libcppPath),
                    to: dest
                )
            }
        } else {
            print("  Warning: libc++_shared.so not found in Swift SDK; APK may not run correctly")
        }

        print("[4/6] Adding native libraries...")
        try exec(["/usr/bin/zip", "-r", "-0", baseApk.path, "lib/"], at: stagingDir)

        // ── Step 5: Align APK ────────────────────────────────────────────
        let alignedApk = outputDir.appendingPathComponent("aligned.apk")

        print("[5/6] Aligning APK...")
        try exec(
            [zipalign, "-f", "-p", "4", baseApk.path, alignedApk.path],
            at: outputDir
        )

        // ── Step 6: Sign APK ─────────────────────────────────────────────
        let keystore = try findOrCreateDebugKeystore()
        let finalApk = outputDir.appendingPathComponent("\(product ?? "app").apk")
        try fm.copyItem(at: alignedApk, to: finalApk)

        print("[6/6] Signing APK...")
        try exec(
            [apksigner, "sign",
             "--ks", keystore,
             "--ks-pass", "pass:android",
             "--ks-key-alias", "androiddebugkey",
             finalApk.path],
            at: outputDir
        )

        print("APK built: \(finalApk.path)")

        // ── Optional: install on device ──────────────────────────────────
        if install {
            print("Installing on device...")
            try exec(["adb", "install", "-r", finalApk.path], at: outputDir)
        }
    }

    // MARK: - Process execution

    private func exec(_ arguments: [String], at directory: URL) throws {
        let process = Process()

        if arguments[0].hasPrefix("/") {
            process.executableURL = URL(fileURLWithPath: arguments[0])
            process.arguments = Array(arguments.dropFirst())
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = arguments
        }

        process.currentDirectoryURL = directory
        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            throw PluginError(
                "\(arguments.first ?? "command") failed with exit code \(process.terminationStatus)"
            )
        }
    }

    // MARK: - Android SDK discovery

    private func findAndroidHome() throws -> URL {
        if let home = ProcessInfo.processInfo.environment["ANDROID_HOME"] {
            return URL(fileURLWithPath: home)
        }
        if let home = ProcessInfo.processInfo.environment["ANDROID_SDK_ROOT"] {
            return URL(fileURLWithPath: home)
        }

        let homeDir = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            homeDir.appendingPathComponent("Library/Android/sdk"),
            homeDir.appendingPathComponent("Android/Sdk"),
            URL(fileURLWithPath: "/usr/local/lib/android/sdk"),
        ]
        for candidate in candidates {
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }

        throw PluginError(
            "Android SDK not found. Set the ANDROID_HOME environment variable."
        )
    }

    private func findBuildToolsDir(androidHome: URL) throws -> URL {
        let base = androidHome.appendingPathComponent("build-tools")
        let versions = try FileManager.default
            .contentsOfDirectory(atPath: base.path)
            .filter { !$0.hasPrefix(".") }
            .sorted()
        guard let latest = versions.last else {
            throw PluginError("No build-tools found in \(base.path)")
        }
        return base.appendingPathComponent(latest)
    }

    // MARK: - Architecture mapping

    private func swiftTriple(for abi: String) throws -> String {
        switch abi {
        case "arm64-v8a":    return "aarch64-unknown-linux-android"
        case "armeabi-v7a":  return "armv7-unknown-linux-android"
        case "x86_64":       return "x86_64-unknown-linux-android"
        default:
            throw PluginError("Unsupported ABI: \(abi)")
        }
    }

    private func ndkTriple(for swiftTriple: String) -> String? {
        if swiftTriple.hasPrefix("aarch64") { return "aarch64-linux-android" }
        if swiftTriple.hasPrefix("armv7")   { return "arm-linux-androideabi" }
        if swiftTriple.hasPrefix("x86_64")  { return "x86_64-linux-android" }
        return nil
    }

    // MARK: - Swift runtime discovery

    private func swiftResourceArch(for triple: String) -> String? {
        if triple.hasPrefix("aarch64") { return "swift-aarch64" }
        if triple.hasPrefix("armv7")   { return "swift-armv7" }
        if triple.hasPrefix("x86_64")  { return "swift-x86_64" }
        return nil
    }

    private func findSwiftRuntimeDir(triple: String) -> URL? {
        guard let arch = swiftResourceArch(for: triple) else { return nil }
        let homeDir = FileManager.default.homeDirectoryForCurrentUser
        let sdkSearchPaths = [
            homeDir.appendingPathComponent("Library/org.swift.swiftpm/swift-sdks"),
            homeDir.appendingPathComponent(".config/swiftpm/swift-sdks"),
            homeDir.appendingPathComponent(".swiftpm/swift-sdks"),
        ]

        for sdkDir in sdkSearchPaths {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: sdkDir.path) else {
                continue
            }
            for item in items where item.hasSuffix(".artifactbundle") {
                let candidate = sdkDir
                    .appendingPathComponent(item)
                    .appendingPathComponent("swift-android/swift-resources/usr/lib/\(arch)/android")
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }

    // MARK: - libc++_shared.so discovery

    private func findLibCppShared(triple: String) -> String? {
        guard let ndk = ndkTriple(for: triple) else { return nil }
        let homeDir = FileManager.default.homeDirectoryForCurrentUser
        let sdkSearchPaths = [
            homeDir.appendingPathComponent("Library/org.swift.swiftpm/swift-sdks"),
            homeDir.appendingPathComponent(".config/swiftpm/swift-sdks"),
            homeDir.appendingPathComponent(".swiftpm/swift-sdks"),
        ]

        for sdkDir in sdkSearchPaths {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: sdkDir.path) else {
                continue
            }
            for item in items where item.hasSuffix(".artifactbundle") {
                let candidate = sdkDir
                    .appendingPathComponent(item)
                    .appendingPathComponent("swift-android/ndk-sysroot/usr/lib/\(ndk)/libc++_shared.so")
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate.path
                }
            }
        }
        return nil
    }

    // MARK: - Debug keystore

    private func findOrCreateDebugKeystore() throws -> String {
        let homeDir = FileManager.default.homeDirectoryForCurrentUser
        let keystorePath = homeDir
            .appendingPathComponent(".android")
            .appendingPathComponent("debug.keystore")
            .path

        if FileManager.default.fileExists(atPath: keystorePath) {
            return keystorePath
        }

        // Create the directory and a fresh debug keystore
        let androidDir = homeDir.appendingPathComponent(".android")
        try? FileManager.default.createDirectory(at: androidDir, withIntermediateDirectories: true)

        try exec(
            ["keytool", "-genkeypair",
             "-keystore", keystorePath,
             "-storepass", "android",
             "-alias", "androiddebugkey",
             "-keypass", "android",
             "-keyalg", "RSA",
             "-keysize", "2048",
             "-validity", "10000",
             "-dname", "CN=Android Debug,O=Android,C=US"],
            at: androidDir
        )

        return keystorePath
    }
}