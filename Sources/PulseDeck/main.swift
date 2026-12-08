import Foundation

if CommandLine.arguments.dropFirst() == ["--fan-service"] {
    do {
        try FanService.run()
    } catch {
        FileHandle.standardError.write(Data("PulseDeck fan service: \(error)\n".utf8))
        exit(EXIT_FAILURE)
    }
} else if CommandLine.arguments.dropFirst() == ["--network-packet-service"] {
    do {
        try PacketCounterService.run()
    } catch {
        FileHandle.standardError.write(Data("PulseDeck packet service: \(error)\n".utf8))
        exit(EXIT_FAILURE)
    }
} else if CommandLine.arguments.dropFirst() == ["--process-disk-service"] {
    do {
        try ProcessDiskService.run()
    } catch {
        FileHandle.standardError.write(Data("PulseDeck process disk service: \(error)\n".utf8))
        exit(EXIT_FAILURE)
    }
} else if CommandLine.arguments.dropFirst() == ["--sample"] {
    let sampler = Sampler()
    _ = sampler.sample()
    let memoryDeadline = DispatchTime.now() + .seconds(3)
    Thread.sleep(forTimeInterval: 1)
    sampler.waitForProcessMemoryFallback(until: memoryDeadline)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    FileHandle.standardOutput.write(try encoder.encode(sampler.sample()))
    print()
} else if let screenshotCommand = ScreenshotCommand.parse(arguments: Array(CommandLine.arguments.dropFirst())) {
    do {
        if try ApplicationInstance.acquire() {
            PulseDeckApp.main()
        } else {
            exit(ScreenshotAutomation.sendFromCLI(screenshotCommand))
        }
    } catch {
        FileHandle.standardError.write(Data("PulseDeck could not run screenshot command: \(error)\n".utf8))
        exit(EXIT_FAILURE)
    }
} else {
    do {
        if try ApplicationInstance.acquire() {
            PulseDeckApp.main()
        } else {
            ApplicationInstance.reopen()
        }
    } catch {
        FileHandle.standardError.write(Data("PulseDeck could not start: \(error)\n".utf8))
        exit(EXIT_FAILURE)
    }
}
