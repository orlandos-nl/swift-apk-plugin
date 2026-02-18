import PackagePlugin
import Foundation

enum PluginError: Error {
    case argumentError(String)
    case buildError
    case productNotExecutable(String)
}

@main
struct BundleAPKCommand: CommandPlugin {
    func performCommand(context: PluginContext, arguments: [String]) async throws {
        var extractor = ArgumentExtractor(arguments)
        if extractor.extractFlag(named: "help") > 0 {
                print(
                """
                USAGE: build-apk <options>

                OPTIONS
                  --product      Product to include in the image
                  --resources    Directory of resources to include in the image

                Other arguments are passed to the apktool helper.
                """
            )
            return
        }
        
        // The plugin must extract the --product argument, if present, so it can ask Swift Package Manager to rebuild it.
        // All other arguments can be passed straight through to the helper tool.
        //
        // * If --product is specified on the command line, use it.
        // * Otherwise, if the package only defines one product, use that.
        // * Otherwise there are multiple possible products, so the user must choose which one to use.

        let products = context.package.products.filter { !($0 is ExecutableProduct) }.map { $0.name }

        let productName: String
        if let productArg = extractor.extractOption(named: "product").first {
            guard products.contains(productArg) else { throw PluginError.productNotExecutable(productArg) }
            productName = productArg
        } else if products.count == 1 {
            productName = products[0]
        } else {
            throw PluginError.argumentError("Please specify which executable product to include in the image")
        }

        // Run the apktool helper which handles the Android cross-compilation build
        Diagnostics.remark("Bundling APK for product: \(productName)")
        let helperURL = try context.tool(named: "apktool").url

        var helperArgs = ["--product", productName]
        helperArgs += extractor.remainingArguments

        let process = Process()
        process.executableURL = helperURL
        process.arguments = helperArgs
        process.currentDirectoryURL = URL(fileURLWithPath: context.package.directoryURL.path)
        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            throw PluginError.buildError
        }
    }
}
