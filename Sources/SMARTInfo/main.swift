import Foundation

// Handle headless CLI modes before initializing AppKit / SwiftUI GUI
if CommandLine.arguments.contains("--usb-capture") {
    USBSmartReader.runCaptureHelperCLI(arguments: CommandLine.arguments)
}

if CommandLine.arguments.contains("--usb-smart") {
    USBSmartReader.runHeadlessCLI(arguments: CommandLine.arguments)
}

if CommandLine.arguments.contains("--probe") {
    SMARTInfoApp.runProbeCLI()
}

SMARTInfoApp.main()
