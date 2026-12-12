//
//  LoggingConfigurationTests.swift
//  NostrKitTests
//
//  What the logging configuration lets through.
//

import Testing
import OSLog
@testable import NostrKit

@Suite("Logging configuration")
struct LoggingConfigurationTests {
    private static let levels: [OSLogType] = [.debug, .info, .default, .error, .fault]

    private func levelsLogged(by configuration: LoggingConfiguration) async -> [Bool] {
        var logged: [Bool] = []
        for level in Self.levels {
            logged.append(await configuration.shouldLog(category: .relay, level: level))
        }
        return logged
    }

    @Test("everything is logged until a level is set")
    func everythingAtFirst() async {
        let configuration = LoggingConfiguration()

        #expect(await levelsLogged(by: configuration) == [true, true, true, true, true])
    }

    @Test("a level lets through itself and what is more important")
    func minimumLevel() async {
        let configuration = LoggingConfiguration()

        await configuration.setLogLevel(.info)
        #expect(await levelsLogged(by: configuration) == [false, true, true, true, true])

        await configuration.setLogLevel(.default)
        #expect(await levelsLogged(by: configuration) == [false, false, true, true, true])

        await configuration.setLogLevel(.error)
        #expect(await levelsLogged(by: configuration) == [false, false, false, true, true])

        await configuration.setLogLevel(.fault)
        #expect(await levelsLogged(by: configuration) == [false, false, false, false, true])

        await configuration.setLogLevel(.debug)
        #expect(await levelsLogged(by: configuration) == [true, true, true, true, true])
    }

    @Test("a category that is not enabled is not logged, nor anything once logging is off")
    func categoriesAndSwitch() async {
        let configuration = LoggingConfiguration()

        await configuration.enableCategories([.nwc, .nip46])
        #expect(await configuration.shouldLog(category: .nwc, level: .error))
        #expect(await !configuration.shouldLog(category: .relay, level: .fault))

        await configuration.setEnabled(false)
        #expect(await !configuration.shouldLog(category: .nwc, level: .fault))

        await configuration.setEnabled(true)
        #expect(await configuration.shouldLog(category: .nwc, level: .debug))
    }
}
