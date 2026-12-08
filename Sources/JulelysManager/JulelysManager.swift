import ArgumentParser
import Entities
import Foundation

@main
struct JulelysManager: ParsableCommand {
    enum Mode: String {
        case real
        case app
        case console
        case stream

        static func mode(_ string: String?) -> Mode {
            switch string {
            case Mode.real.rawValue:
                return .real
            case Mode.app.rawValue:
                return .app
            case Mode.console.rawValue:
                return .console
            case Mode.stream.rawValue:
                return .stream
            default:
                return .real
            }
        }
    }

    static var configuration = CommandConfiguration(
        commandName: "julelysmanager",
        abstract: "Run sequence for Julelys",
        version: "0.1.0",
        subcommands: []
    )

    @Option(help: "Executes mode: [real, app, console, stream]")
    var mode: String = "real"

    @Option(help: "Host to stream frames to, used by --mode stream")
    var host: String = "192.168.1.50"

    @Option(help: "UDP port to stream frames to, used by --mode stream")
    var port: UInt16 = 2412

    @Option(help: "Seconds each sequence runs when several are active, used by --mode stream")
    var slotSeconds: Double = 60

    @Option(help: "SPI device, used by --mode real (/dev/spidev0.0 on a Raspberry Pi, /dev/spidev1.1 on the Orange Pi)")
    var spiPath: String = "/dev/spidev1.1"

    @Option(help: "Matrix width")
    var matrixWidth: Int = 8

    @Option(help: "Matrix height")
    var matrixHeight: Int = 55
    
    func run() {
        // Ignore SIGPIPE to prevent crashes when clients disconnect
        signal(SIGPIPE, SIG_IGN)

        var sequences = loadAllSequence()

        // Load saved active sequences from last session
        let savedActiveNames = CustomSequenceStorage.loadActiveSequences()
        var activeSequences = savedActiveNames.compactMap { name in
            sequences.first { $0.info.name == name }
        }

        if !activeSequences.isEmpty {
            fputs("▶️ Resuming with \(activeSequences.count) sequence(s): \(savedActiveNames.joined(separator: ", "))\n", stderr)
        }

        print("\u{1B}[2J")
        print("\u{1B}[\(1);\(0)HLED will start:")

        let executesMode: Mode = .mode(mode)

        let controller: LedControllerProtocol

        switch executesMode {
        case .real:
            controller = SPIBasedLedController(
                sequences: activeSequences.map { $0.sequence },
                matrixWidth: matrixWidth,
                matrixHeight: matrixHeight,
                spiPath: spiPath
            )
        case .app:
            controller = WindowController(
                sequences: activeSequences.map { $0.sequence },
                matrixWidth: matrixWidth,
                matrixHeight: matrixHeight
            )
        case .console:
            controller = ConsoleController(
                sequences: activeSequences.map { $0.sequence },
                matrixWidth: matrixWidth,
                matrixHeight: matrixHeight
            )
        case .stream:
            controller = NetworkLedController(
                sequences: activeSequences.map { $0.sequence },
                matrixWidth: matrixWidth,
                matrixHeight: matrixHeight,
                host: host,
                port: port,
                slotSeconds: slotSeconds
            )
        }

        let width = matrixWidth
        let height = matrixHeight

        Task {
            await startDaemon(
                allSequences: {
                    sequences.map({ $0.info })
                },
                runSequences: { names in
                    activeSequences = names.compactMap { name in
                        sequences.first { $0.info.name == name }
                    }
                    controller.update(activeSequences.map { $0.sequence })

                    // Save active sequences to disk
                    CustomSequenceStorage.saveActiveSequences(names)
                },
                createSequence: { name, description, jsCode in
                    // Check if sequence already exists
                    if sequences.contains(where: { $0.info.name == name }) {
                        return (false, "Sequence with name '\(name)' already exists")
                    }

                    // Save to disk
                    do {
                        let id = try CustomSequenceStorage.save(name: name, description: description, jsCode: jsCode)

                        let newSequence = SequenceData(
                            id: id,
                            name: name,
                            description: description,
                            sequence: JSSequence(matrixWidth: width, matrixHeight: height, jsCode: jsCode)
                        )
                        sequences.append(newSequence)

                        fputs("💾 Saved new sequence '\(name)' to disk\n", stderr)
                        return (true, nil)
                    } catch {
                        return (false, "Failed to save sequence: \(error.localizedDescription)")
                    }
                },
                updateSequence: { name, description, jsCode in
                    // Update on disk
                    do {
                        try CustomSequenceStorage.update(name: name, description: description, jsCode: jsCode)

                        // Update in-memory sequence list
                        if let index = sequences.firstIndex(where: { $0.info.name == name }) {
                            let oldInfo = sequences[index].info
                            let newSequence = SequenceData(
                                id: oldInfo.id,
                                name: oldInfo.name,
                                description: description ?? oldInfo.description,
                                sequence: JSSequence(matrixWidth: width, matrixHeight: height, jsCode: jsCode)
                            )
                            sequences[index] = newSequence

                            // Update active sequences if this sequence is active
                            if let activeIndex = activeSequences.firstIndex(where: { $0.info.name == name }) {
                                activeSequences[activeIndex] = newSequence
                                // Refresh the controller with updated sequences
                                controller.update(activeSequences.map { $0.sequence })
                                fputs("🔄 Refreshed active sequence '\(name)'\n", stderr)
                            }
                        }

                        fputs("✏️ Updated sequence '\(name)'\n", stderr)
                        return (true, nil)
                    } catch {
                        return (false, error.localizedDescription)
                    }
                },
                deleteSequence: { name in
                    // Only custom sequences live in storage; built-ins ship with the app.
                    guard CustomSequenceStorage.getCode(name: name) != nil else {
                        return (false, "Sequence '\(name)' is built in or does not exist; only custom sequences can be deleted")
                    }
                    do {
                        try CustomSequenceStorage.delete(name: name)
                    } catch {
                        return (false, error.localizedDescription)
                    }
                    sequences.removeAll { $0.info.name == name }

                    if activeSequences.contains(where: { $0.info.name == name }) {
                        activeSequences.removeAll { $0.info.name == name }
                        controller.update(activeSequences.map { $0.sequence })
                        CustomSequenceStorage.saveActiveSequences(activeSequences.map { $0.info.name })
                        fputs("🔄 Removed '\(name)' from the active sequences\n", stderr)
                    }

                    fputs("🗑️ Deleted sequence '\(name)'\n", stderr)
                    return (true, nil)
                },
                getStatus: {
                    StatusResponse(
                        isRunning: true,
                        activeSequences: activeSequences.map { $0.info.name },
                        availableSequencesCount: sequences.count,
                        matrixWidth: width,
                        matrixHeight: height,
                        mode: executesMode.rawValue
                    )
                },
                previewSequence: { name in
                    // Find the sequence by name
                    guard let sequence = sequences.first(where: { $0.info.name == name })?.sequence as? JSSequence else {
                        return PreviewResponse.failure(
                            sequenceName: name,
                            error: "Sequence '\(name)' not found"
                        )
                    }

                    // Get the JS code for the sequence
                    let jsCode: String
                    if let codeData = CustomSequenceStorage.getCode(name: name) {
                        jsCode = codeData.jsCode
                    } else if let bundlePath = Bundle.module.path(forResource: "SequencesJS", ofType: nil), let jsFile = sequence.jsFile {
                        let filePath = bundlePath + "/" + jsFile
                        guard let code = try? String(contentsOfFile: filePath, encoding: .utf8) else {
                            return PreviewResponse.failure(
                                sequenceName: name,
                                error: "Only JavaScript sequences can be previewed"
                            )
                        }
                        jsCode = code
                    } else {
                        return PreviewResponse.failure(
                            sequenceName: name,
                            error: "Only JavaScript sequences can be previewed"
                        )
                    }

                    let previewController = PreviewController(
                        matrixWidth: width,
                        matrixHeight: height
                    )

                    fputs("🎬 Generating HTML preview for '\(name)'...\n", stderr)

                    let htmlContent = previewController.generateHTMLWithCode(sequenceName: name, jsCode: jsCode)

                    // Save to file for convenience
                    let outputDir = CustomSequenceStorage.directoryURL.deletingLastPathComponent().appendingPathComponent("Previews")
                    try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
                    let outputPath = outputDir.appendingPathComponent("\(name.replacingOccurrences(of: " ", with: "_")).html").path
                    try? htmlContent.write(toFile: outputPath, atomically: true, encoding: .utf8)

                    fputs("✅ HTML preview generated: \(outputPath)\n", stderr)
                    return PreviewResponse(
                        success: true,
                        sequenceName: name,
                        htmlPath: outputPath,
                        htmlContent: htmlContent
                    )
                }
            )
        }

        controller.start()
    }
    
    func startDaemon(
        allSequences: @escaping () -> [SequenceInfo],
        runSequences: @escaping ([String]) -> Void = { _ in },
        createSequence: @escaping (String, String, String) -> (success: Bool, error: String?) = { _, _, _ in (false, "Not supported") },
        updateSequence: @escaping (String, String?, String) -> (success: Bool, error: String?) = { _, _, _ in (false, "Not supported") },
        deleteSequence: @escaping (String) -> (success: Bool, error: String?) = { _ in (false, "Not supported") },
        getStatus: @escaping () -> StatusResponse,
        previewSequence: @escaping (String) -> PreviewResponse = { name in PreviewResponse.failure(sequenceName: name, error: "Not supported") }
    ) async {
        do {
            try await JulelysDaemon.start { inquiry in
                switch inquiry.cmd {
                case .getSequences:
                    let sequences = allSequences()
                    let all = AllSequences(sequences: sequences)
                    return all
                case .turnOn:
                    let resp = ["status": "on"]
                    return resp

                case .turnOff:
                    let resp = ["status": "off"]
                    return resp

                case .getStatus:
                    return getStatus()

                case .runSequences:
                    guard let names = inquiry.names else {
                        return RunSequencesResponse(status: "not running")
                    }

                    runSequences(names)

                    return RunSequencesResponse(status: "running")

                case .createSequence:
                    guard let name = inquiry.sequenceName,
                          let description = inquiry.sequenceDescription,
                          let jsCode = inquiry.jsCode else {
                        return CreateSequenceResponse(
                            status: "error",
                            error: "Missing required fields: sequenceName, sequenceDescription, or jsCode"
                        )
                    }

                    let result = createSequence(name, description, jsCode)

                    if result.success {
                        return CreateSequenceResponse(status: "created", sequenceName: name)
                    } else {
                        return CreateSequenceResponse(status: "error", error: result.error)
                    }

                case .updateSequence:
                    guard let name = inquiry.sequenceName,
                          let jsCode = inquiry.jsCode else {
                        return CreateSequenceResponse(
                            status: "error",
                            error: "Missing required fields: sequenceName or jsCode"
                        )
                    }

                    let result = updateSequence(name, inquiry.sequenceDescription, jsCode)

                    if result.success {
                        return CreateSequenceResponse(status: "updated", sequenceName: name)
                    } else {
                        return CreateSequenceResponse(status: "error", error: result.error)
                    }

                case .deleteSequence:
                    guard let name = inquiry.sequenceName else {
                        return CreateSequenceResponse(status: "error", error: "Missing required field: sequenceName")
                    }

                    let result = deleteSequence(name)

                    if result.success {
                        return CreateSequenceResponse(status: "deleted", sequenceName: name)
                    } else {
                        return CreateSequenceResponse(status: "error", error: result.error)
                    }

                case .getSequenceCode:
                    guard let name = inquiry.sequenceName else {
                        return SequenceCodeResponse(
                            name: "",
                            description: "",
                            jsCode: nil,
                            isCustom: false,
                            error: "Missing required field: sequenceName"
                        )
                    }

                    // Check if it's a custom sequence
                    if let codeData = CustomSequenceStorage.getCode(name: name) {
                        return SequenceCodeResponse(
                            name: name,
                            description: codeData.description,
                            jsCode: codeData.jsCode,
                            isCustom: true
                        )
                    }

                    // Check if it exists as a built-in sequence
                    let sequenceList = allSequences()
                    if let info = sequenceList.first(where: { $0.name == name }) {
                        let jsCode = BuiltinSequenceMetadata.code(named: name)
                        return SequenceCodeResponse(
                            name: info.name,
                            description: info.description,
                            jsCode: jsCode,
                            isCustom: false,
                            error: jsCode == nil ? "Could not read the built-in sequence's JS file" : nil
                        )
                    }

                    return SequenceCodeResponse.notFound(name)

                case .previewSequence:
                    guard let name = inquiry.sequenceName else {
                        return PreviewResponse.failure(
                            sequenceName: "",
                            error: "Missing required field: sequenceName"
                        )
                    }

                    return previewSequence(name)
                }
            }
        } catch {
            print(error)
        }
    }
    
    func loadAllSequence() -> [SequenceData] {
        var sequences: [SequenceData] = []

        // Auto-discover built-in JS sequences from SequencesJS folder
        if let bundlePath = Bundle.module.path(forResource: "SequencesJS", ofType: nil) {
            let bundleURL = URL(fileURLWithPath: bundlePath)

            do {
                let files = try FileManager.default.contentsOfDirectory(at: bundleURL, includingPropertiesForKeys: nil)
                let jsonFiles = files.filter { $0.pathExtension == "json" }

                for jsonFile in jsonFiles {
                    let jsonData = try Data(contentsOf: jsonFile)
                    let metadata = try JSONDecoder().decode(BuiltinSequenceMetadata.self, from: jsonData)

                    // Find matching JS file
                    let jsFileName = jsonFile.deletingPathExtension().lastPathComponent + ".js"

                    let sequenceData = SequenceData(
                        id: metadata.id,
                        name: metadata.name,
                        description: metadata.description,
                        sequence: JSSequence(matrixWidth: matrixWidth, matrixHeight: matrixHeight, jsFile: jsFileName)
                    )
                    sequences.append(sequenceData)
                }
            } catch {
                fputs("⚠️ Error loading built-in sequences: \(error)\n", stderr)
            }
        }

        // Sort sequences by name for consistent ordering
        sequences.sort { $0.info.name < $1.info.name }

        // Load custom sequences from disk
        let customSequences = CustomSequenceStorage.loadAll(matrixWidth: matrixWidth, matrixHeight: matrixHeight)
        sequences.append(contentsOf: customSequences)

        fputs("🎄 Loaded \(sequences.count) sequences (\(sequences.count - customSequences.count) built-in, \(customSequences.count) custom)\n", stderr)

        return sequences
    }
}

struct BuiltinSequenceMetadata: Codable {
    let id: String
    let name: String
    let description: String

    /// JavaScript of the built-in sequence with this name, read from the bundle.
    static func code(named name: String) -> String? {
        guard let bundlePath = Bundle.module.path(forResource: "SequencesJS", ofType: nil),
              let files = try? FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: bundlePath), includingPropertiesForKeys: nil
              ) else { return nil }

        for jsonFile in files where jsonFile.pathExtension == "json" {
            guard let data = try? Data(contentsOf: jsonFile),
                  let metadata = try? JSONDecoder().decode(Self.self, from: data),
                  metadata.name == name else { continue }
            let jsFile = jsonFile.deletingPathExtension().appendingPathExtension("js")
            return try? String(contentsOf: jsFile, encoding: .utf8)
        }
        return nil
    }
}

struct SequenceData {
    let info: SequenceInfo
    let sequence: SequenceType

    init(id: String, name: String, description: String, sequence: SequenceType) {
        self.info = .init(id: id, name: name, description: description)
        self.sequence = sequence
    }
}

struct CustomSequenceMetadata: Codable {
    let id: String
    let name: String
    let description: String
    let jsFileName: String
}

enum CustomSequenceStorage {
    static var directoryURL: URL {
        let baseURL: URL
        #if os(Linux)
        baseURL = URL(fileURLWithPath: NSHomeDirectory())
        #else
        baseURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        #endif
        return baseURL.appendingPathComponent("Julelys/CustomSequences")
    }

    static func ensureDirectoryExists() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directoryURL.path) {
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
    }

    static func save(name: String, description: String, jsCode: String) throws -> String {
        try ensureDirectoryExists()

        let id = name.lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "/", with: "_")
        let jsFileName = "\(id).js"

        let jsFileURL = directoryURL.appendingPathComponent(jsFileName)
        let metadataURL = directoryURL.appendingPathComponent("\(id).json")

        try jsCode.write(to: jsFileURL, atomically: true, encoding: .utf8)

        let metadata = CustomSequenceMetadata(
            id: id,
            name: name,
            description: description,
            jsFileName: jsFileName
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        let metadataData = try encoder.encode(metadata)
        try metadataData.write(to: metadataURL)

        return id
    }

    static func loadAll(matrixWidth: Int, matrixHeight: Int) -> [SequenceData] {
        let fm = FileManager.default

        guard fm.fileExists(atPath: directoryURL.path) else {
            return []
        }

        var sequences: [SequenceData] = []

        do {
            let files = try fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil)
            let metadataFiles = files.filter { $0.pathExtension == "json" }

            for metadataURL in metadataFiles {
                do {
                    let data = try Data(contentsOf: metadataURL)
                    let metadata = try JSONDecoder().decode(CustomSequenceMetadata.self, from: data)

                    let jsFileURL = directoryURL.appendingPathComponent(metadata.jsFileName)
                    let jsCode = try String(contentsOf: jsFileURL, encoding: .utf8)

                    let sequence = SequenceData(
                        id: metadata.id,
                        name: metadata.name,
                        description: metadata.description,
                        sequence: JSSequence(matrixWidth: matrixWidth, matrixHeight: matrixHeight, jsCode: jsCode)
                    )
                    sequences.append(sequence)

                    fputs("📂 Loaded custom sequence: \(metadata.name)\n", stderr)
                } catch {
                    fputs("⚠️ Failed to load sequence from \(metadataURL.lastPathComponent): \(error)\n", stderr)
                }
            }
        } catch {
            fputs("⚠️ Failed to read custom sequences directory: \(error)\n", stderr)
        }

        return sequences
    }

    static func update(name: String, description: String?, jsCode: String) throws {
        let fm = FileManager.default

        guard fm.fileExists(atPath: directoryURL.path) else {
            throw StorageError.sequenceNotFound(name)
        }

        // Find the metadata file by name
        let files = try fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil)
        let metadataFiles = files.filter { $0.pathExtension == "json" }

        for metadataURL in metadataFiles {
            let data = try Data(contentsOf: metadataURL)
            let metadata = try JSONDecoder().decode(CustomSequenceMetadata.self, from: data)

            if metadata.name == name {
                // Update JS file
                let jsFileURL = directoryURL.appendingPathComponent(metadata.jsFileName)
                try jsCode.write(to: jsFileURL, atomically: true, encoding: .utf8)

                // Update metadata if description changed
                if let newDescription = description {
                    let updatedMetadata = CustomSequenceMetadata(
                        id: metadata.id,
                        name: metadata.name,
                        description: newDescription,
                        jsFileName: metadata.jsFileName
                    )
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = .prettyPrinted
                    let metadataData = try encoder.encode(updatedMetadata)
                    try metadataData.write(to: metadataURL)
                }

                return
            }
        }

        throw StorageError.sequenceNotFound(name)
    }

    static func delete(name: String) throws {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil)) ?? []

        for metadataURL in files where metadataURL.pathExtension == "json" {
            guard let data = try? Data(contentsOf: metadataURL),
                  let metadata = try? JSONDecoder().decode(CustomSequenceMetadata.self, from: data),
                  metadata.name == name else { continue }

            let jsFileURL = directoryURL.appendingPathComponent(metadata.jsFileName)
            if fm.fileExists(atPath: jsFileURL.path) {
                try fm.removeItem(at: jsFileURL)
            }
            try fm.removeItem(at: metadataURL)
            return
        }

        throw StorageError.sequenceNotFound(name)
    }

    static func getCode(name: String) -> (jsCode: String, description: String)? {
        let fm = FileManager.default

        guard fm.fileExists(atPath: directoryURL.path) else {
            return nil
        }

        do {
            let files = try fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil)
            let metadataFiles = files.filter { $0.pathExtension == "json" }

            for metadataURL in metadataFiles {
                let data = try Data(contentsOf: metadataURL)
                let metadata = try JSONDecoder().decode(CustomSequenceMetadata.self, from: data)

                if metadata.name == name {
                    let jsFileURL = directoryURL.appendingPathComponent(metadata.jsFileName)
                    let jsCode = try String(contentsOf: jsFileURL, encoding: .utf8)
                    return (jsCode, metadata.description)
                }
            }
        } catch {
            fputs("⚠️ Failed to get code for '\(name)': \(error)\n", stderr)
        }

        return nil
    }

    enum StorageError: Error, LocalizedError {
        case sequenceNotFound(String)

        var errorDescription: String? {
            switch self {
            case .sequenceNotFound(let name):
                return "Sequence '\(name)' not found. Only custom sequences can be updated."
            }
        }
    }

    // MARK: - Active Sequences Persistence

    private static var activeSequencesFileURL: URL {
        let baseURL: URL
        #if os(Linux)
        baseURL = URL(fileURLWithPath: NSHomeDirectory())
        #else
        baseURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        #endif
        return baseURL.appendingPathComponent("Julelys/active_sequences.json")
    }

    static func saveActiveSequences(_ names: [String]) {
        do {
            try ensureDirectoryExists()
            let encoder = JSONEncoder()
            encoder.outputFormatting = .prettyPrinted
            let data = try encoder.encode(names)
            try data.write(to: activeSequencesFileURL)
            fputs("💾 Saved active sequences: \(names.joined(separator: ", "))\n", stderr)
        } catch {
            fputs("⚠️ Failed to save active sequences: \(error)\n", stderr)
        }
    }

    static func loadActiveSequences() -> [String] {
        let fm = FileManager.default

        guard fm.fileExists(atPath: activeSequencesFileURL.path) else {
            return []
        }

        do {
            let data = try Data(contentsOf: activeSequencesFileURL)
            let names = try JSONDecoder().decode([String].self, from: data)
            fputs("📂 Loaded active sequences: \(names.joined(separator: ", "))\n", stderr)
            return names
        } catch {
            fputs("⚠️ Failed to load active sequences: \(error)\n", stderr)
            return []
        }
    }
}
