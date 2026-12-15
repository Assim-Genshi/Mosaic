import Mosaic

@main
enum App {
	static func main() {
		if CommandLine.arguments.contains("--mcp") {
			MCPStdioBridge.run()
		}

		MainActor.assumeIsolated {
			MosaicAppDelegate.main()
		}
	}
}
