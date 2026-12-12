//
//  NetworkServer.swift
//  LosslessSwitcherNetworkServer
//
//  Created by Kris Roberts on 4/7/23.
//

import Foundation
import Network
import SystemConfiguration
import CoreAudioTypes
import Combine

class NetworkServer {
    var outputDevices: OutputDevices

    private let hostName = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Unknown"
    private var listener: NWListener?
    private var clientConnections: [NWConnection] = []
    private let maximumMessageLength = 1_048_576 // requests are small JSON messages
    private var stateChangesCancellable: AnyCancellable?

    init(_ outputDevices: OutputDevices) {
        self.outputDevices = outputDevices
        observeStateChanges()
    }

    /// Push a fresh ServerResponse to all connected clients whenever state the clients display changes.
    private func observeStateChanges() {
        let changes: [AnyPublisher<Void, Never>] = [
            outputDevices.$currentSampleRate.map { _ in () }.eraseToAnyPublisher(),
            outputDevices.$currentBitDepth.map { _ in () }.eraseToAnyPublisher(),
            outputDevices.$detectedSampleRate.map { _ in () }.eraseToAnyPublisher(),
            outputDevices.$detectedBitDepth.map { _ in () }.eraseToAnyPublisher(),
            outputDevices.$enableBitDepthDetection.map { _ in () }.eraseToAnyPublisher(),
            outputDevices.$enableAutoSwitch.map { _ in () }.eraseToAnyPublisher(),
            outputDevices.$isManualOverrideActive.map { _ in () }.eraseToAnyPublisher(),
            outputDevices.$sampleRatesForCurrentBitDepth.map { _ in () }.eraseToAnyPublisher(),
            outputDevices.$bitDepthsForCurrentSampleRate.map { _ in () }.eraseToAnyPublisher(),
            outputDevices.$selectedOutputDevice.map { _ in () }.eraseToAnyPublisher(),
            outputDevices.$defaultOutputDevice.map { _ in () }.eraseToAnyPublisher(),
        ]
        // @Published emits before the new value is stored, and one switch can change several values.
        // Debouncing on the main queue sends a single update after the values have settled.
        stateChangesCancellable = Publishers.MergeMany(changes)
            .debounce(for: .milliseconds(250), scheduler: DispatchQueue.main)
            .sink { [weak self] in
                self?.updateClients()
            }
    }

    func startListener() {
        let txtRecordData: [String: String] = ["serverHostName": hostName]
        let txtRecord = NWTXTRecord(txtRecordData)

        let tcpParameters = NWParameters.tcp
        let endpointPort = NWEndpoint.Port.any
        
        do {
            listener = try NWListener(using: tcpParameters, on: endpointPort)
        } catch {
            print("startListener: Failed to create listener: \(error) \(timeStamp())")
            return
        }
        
        listener?.service = NWListener.Service(name: "lossless-switcher", type: "_lossless-switcher._tcp", domain: "local", txtRecord: txtRecord)

        listener?.stateUpdateHandler = { newState in
            switch newState {
            case .ready:
                print("stateUpdateHandler: Listener ready \(self.timeStamp())")
            case .failed(let error):
                print("stateUpdateHandler: Listener failed with error: \(error) \(self.timeStamp())")
            default:
                break
            }
        }
        
        listener?.newConnectionHandler = { [weak self] newConnection in
            guard let self else { return }
            self.clientConnections.append(newConnection)
            newConnection.stateUpdateHandler = { [weak self] newState in
                guard let self else { return }
                switch newState {
                case .ready:
                    self.receiveClientMessage(connection: newConnection)
                case .failed(let error):
                    self.closeConnection(newConnection, reason: "failed: \(error)")
                case .cancelled:
                    self.closeConnection(newConnection, reason: "cancelled")
                default:
                    break
                }
            }
            newConnection.start(queue: .main)
        }
        listener?.start(queue: .main)
    }
    
    /// Stop tracking a client connection and cancel it (cancelling twice is harmless).
    private func closeConnection(_ connection: NWConnection, reason: String) {
        guard clientConnections.contains(where: { $0 === connection }) else { return }
        print("closeConnection: \(connection.endpoint) \(reason) \(timeStamp())")
        clientConnections.removeAll { $0 === connection }
        connection.cancel()
    }
    
    /// Read the next request's 4-byte big-endian length prefix.
    func receiveClientMessage(connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                self.closeConnection(connection, reason: "error receiving request length: \(error)")
                return
            }
            guard let data, data.count == 4 else {
                self.closeConnection(connection, reason: isComplete ? "closed by client" : "incomplete request length")
                return
            }
            let length = Int(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.bigEndian)
            guard length > 0, length <= self.maximumMessageLength else {
                self.closeConnection(connection, reason: "invalid request length \(length)")
                return
            }
            print("receiveClientMessage: New request, length: \(length) bytes")
            self.receiveData(connection: connection, totalLength: length, receivedData: Data())
        }
    }
    
    /// Read the request body until `totalLength` bytes have arrived, then decode and process it.
    func receiveData(connection: NWConnection, totalLength: Int, receivedData: Data) {
        let remainingLength = totalLength - receivedData.count
        connection.receive(minimumIncompleteLength: 1, maximumLength: remainingLength) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                self.closeConnection(connection, reason: "error receiving request data: \(error)")
                return
            }
            let receivedData = receivedData + (data ?? Data())
            if receivedData.count == totalLength {
                do {
                    let clientMessage = try JSONDecoder().decode(ClientMessage.self, from: receivedData)
                    print("receiveData: received/decoded: \(clientMessage.description)")
                    self.processClientMessage(clientMessage, connection: connection)
                } catch {
                    // The length prefix keeps the stream in step, so skip this message and keep the connection.
                    print("receiveData: skipping message that failed to decode: \(error) \(self.timeStamp())")
                    self.receiveClientMessage(connection: connection)
                }
            } else if isComplete {
                self.closeConnection(connection, reason: "closed by client mid-request")
            } else {
                self.receiveData(connection: connection, totalLength: totalLength, receivedData: receivedData)
            }
        }
    }

    func processClientMessage(_ clientMessage: ClientMessage, connection: NWConnection) {
        switch clientMessage.request {
        case .refresh:
            self.sendServerResponse(self.getResponseData(), connection: connection)
            break
        case .setCurrentToDetected:
            outputDevices.setCurrentToDetected()
        case .toggleAutoSwitching:
            Defaults.shared.userPreferAutoSwitch.toggle()
        case .toggleBitDepthDetection:
            Defaults.shared.userPreferBitDepthDetection.toggle()
        case .setDeviceSampleRate(let asbdRate):
            outputDevices.manualSetFormat(asbdRate.audioStreamBasicDescription)
        case .setDeviceBitDepth(let asbdBits):
            outputDevices.manualSetFormat(asbdBits.audioStreamBasicDescription)
        }
        
        // Call receiveClientMessage(connection:) again to continue listening for messages
        self.receiveClientMessage(connection: connection)
    }
    
    func getResponseData() -> ServerResponse {
        // Upstream stores currentSampleRate in kHz; the wire protocol uses Hz.
        // 1 Hz / 0 bit are the protocol's "unknown" values.
        let currentSampleRateHz = (self.outputDevices.currentSampleRate ?? 0.001) * 1000
        let currentBitDepth = UInt32(max(self.outputDevices.currentBitDepth ?? 0, 0))
        let detectedSampleRateHz = (self.outputDevices.detectedSampleRate ?? 0.001) * 1000
        let detectedBitDepth = UInt32(max(self.outputDevices.detectedBitDepth ?? 0, 0))
        let device = self.outputDevices.selectedOutputDevice ?? self.outputDevices.defaultOutputDevice
        let response = ServerResponse(
            currentSampleRate: currentSampleRateHz,
            currentBitDepth: currentBitDepth,
            detectedSampleRate: detectedSampleRateHz,
            detectedBitDepth: detectedBitDepth,
            autoSwitchingEnabled: self.outputDevices.enableAutoSwitch,
            bitDepthDetectionEnabled: self.outputDevices.enableBitDepthDetection,
            manualOverrideActive: self.outputDevices.isManualOverrideActive,
            sampleRatesForCurrentBitDepth: self.outputDevices.sampleRatesForCurrentBitDepth.map { CodableAudioStreamBasicDescription(from: $0) },
            bitDepthsForCurrentSampleRate: self.outputDevices.bitDepthsForCurrentSampleRate.map { CodableAudioStreamBasicDescription(from: $0) },
            defaultOutputDeviceName: device?.name ?? "Unknown Output Device",
            serverHostName: self.hostName,
            timeStamp: self.timeStamp()
        )
        return response
    }
    
    func timeStamp() -> String {
        let currentDate = Date()
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return dateFormatter.string(from: currentDate)
    }
    
    func cleanupInactiveConnections() {
        clientConnections.removeAll { connection in
            switch connection.state {
            case .failed(_):
                //print("Closing connection due to failure: \(connection.debugDescription)")
                connection.cancel()
                return true
            case .cancelled:
                //print("Closing connection due to cancellation: \(connection.debugDescription)")
                connection.cancel()
                return true
            default:
                //print("cleanupInactiveConnections: Leaving \(connection.state) - \(connection.endpoint)")
                return false
            }
        }
    }
    
    func updateClients() {
        // Call cleanupInactiveConnections to remove connections that are not in .ready state
        cleanupInactiveConnections()

        // Iterate through the client connections and send updates to any that are .ready
        for connection in clientConnections {
            if connection.state == .ready {
                //print("updateClients: About to send to: \(connection.endpoint) \(timeStamp())")
                sendServerResponse(getResponseData(), connection: connection)
            }
        }
    }
    
    func sendServerResponse(_ response: ServerResponse, connection: NWConnection) {
        do {
            let data = try JSONEncoder().encode(response)
            let dataLength = UInt32(data.count)
            let lengthData = withUnsafeBytes(of: dataLength.bigEndian) { Data($0) }
            let combinedData = lengthData + data
            connection.send(content: combinedData, completion: .contentProcessed({ error in
                if let error = error {
                    print("sendServerResponse: Error sending: \(error) \(self.timeStamp())")
                } else {
                    print("sendServerResponse: Sent - Data size: \(data.count) bytes, MTU: \(connection.maximumDatagramSize)")
                    print(" \(response.description)")
                }
            }))
        } catch {
            print("Error encoding ServerResponse: \(error)")
            print(response.description)
        }
    }
}

struct ServerResponse: Codable, CustomStringConvertible {
    let currentSampleRate: Float64
    let currentBitDepth: UInt32
    let detectedSampleRate: Float64
    let detectedBitDepth: UInt32
    let autoSwitchingEnabled: Bool
    let bitDepthDetectionEnabled: Bool
    let manualOverrideActive: Bool // a manual format choice holds until the next track
    let sampleRatesForCurrentBitDepth: [CodableAudioStreamBasicDescription]
    let bitDepthsForCurrentSampleRate: [CodableAudioStreamBasicDescription]
    let defaultOutputDeviceName: String
    let serverHostName: String
    let timeStamp: String
    
    var description: String {
        return "ServerResponse(currentSampleRate: \(currentSampleRate), detectedSampleRate: \(detectedSampleRate), autoSwitchingEnabled: \(autoSwitchingEnabled), manualOverrideActive: \(manualOverrideActive), serverHostName: \(serverHostName), defaultOutputDeviceName: \(defaultOutputDeviceName), timeStamp: \(timeStamp)\n SR4BD: \(sampleRatesForCurrentBitDepth)\n BD4SR: \(bitDepthsForCurrentSampleRate)"
    }
}

struct CodableAudioStreamBasicDescription: Codable, Equatable, CustomStringConvertible {
    let mSampleRate: Float64
    let mFormatID: UInt32
    let mFormatFlags: UInt32
    let mBytesPerPacket: UInt32
    let mFramesPerPacket: UInt32
    let mBytesPerFrame: UInt32
    let mChannelsPerFrame: UInt32
    let mBitsPerChannel: UInt32
    let mReserved: UInt32
    
    init(from audioStreamBasicDescription: AudioStreamBasicDescription) {
        mSampleRate = audioStreamBasicDescription.mSampleRate
        mFormatID = audioStreamBasicDescription.mFormatID
        mFormatFlags = audioStreamBasicDescription.mFormatFlags
        mBytesPerPacket = audioStreamBasicDescription.mBytesPerPacket
        mFramesPerPacket = audioStreamBasicDescription.mFramesPerPacket
        mBytesPerFrame = audioStreamBasicDescription.mBytesPerFrame
        mChannelsPerFrame = audioStreamBasicDescription.mChannelsPerFrame
        mBitsPerChannel = audioStreamBasicDescription.mBitsPerChannel
        mReserved = audioStreamBasicDescription.mReserved
    }
    
    static func ==(lhs: CodableAudioStreamBasicDescription, rhs: CodableAudioStreamBasicDescription) -> Bool {
        return lhs.mSampleRate == rhs.mSampleRate &&
               lhs.mFormatID == rhs.mFormatID &&
               lhs.mFormatFlags == rhs.mFormatFlags &&
               lhs.mBytesPerPacket == rhs.mBytesPerPacket &&
               lhs.mFramesPerPacket == rhs.mFramesPerPacket &&
               lhs.mBytesPerFrame == rhs.mBytesPerFrame &&
               lhs.mChannelsPerFrame == rhs.mChannelsPerFrame &&
               lhs.mBitsPerChannel == rhs.mBitsPerChannel &&
               lhs.mReserved == rhs.mReserved
    }
    
    var description: String {
        return String(format: "%.1fkHz/%dbit ", mSampleRate, mBitsPerChannel)
    }
}

extension CodableAudioStreamBasicDescription {
    var audioStreamBasicDescription: AudioStreamBasicDescription {
        return AudioStreamBasicDescription(
            mSampleRate: self.mSampleRate,
            mFormatID: self.mFormatID,
            mFormatFlags: self.mFormatFlags,
            mBytesPerPacket: self.mBytesPerPacket,
            mFramesPerPacket: self.mFramesPerPacket,
            mBytesPerFrame: self.mBytesPerFrame,
            mChannelsPerFrame: self.mChannelsPerFrame,
            mBitsPerChannel: self.mBitsPerChannel,
            mReserved: self.mReserved
        )
    }
}

enum ClientRequest: Codable, CustomStringConvertible {
    case refresh
    case toggleAutoSwitching
    case toggleBitDepthDetection
    case setDeviceSampleRate(CodableAudioStreamBasicDescription)
    case setDeviceBitDepth(CodableAudioStreamBasicDescription)
    case setCurrentToDetected
    
    var description: String {
        switch self {
        case .refresh:
            return "ClientRequest.refresh"
        case .toggleAutoSwitching:
            return "ClientRequest.toggleAutoSwitching"
        case .toggleBitDepthDetection:
            return "ClientRequest.toggleBitDepthDetection"
        case .setDeviceSampleRate(let asbdRate):
            return "ClientRequest.setDeviceSampleRate(\(asbdRate.mSampleRate))"
        case .setDeviceBitDepth(let asbdBits):
            return "ClientRequest.setDeviceBitDepth(\(asbdBits.mBitsPerChannel))"
        case .setCurrentToDetected:
            return "ClientRequest.setCurentToDetected"
        }
    }
    
    private enum CodingKeys: CodingKey {
        case type
        case sampleRate
        case bitDepth
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        
        switch type {
        case "refresh":
            self = .refresh
        case "toggleAutoSwitching":
            self = .toggleAutoSwitching
        case "toggleBitDepthDetection":
            self = .toggleBitDepthDetection
        case "setDeviceSampleRate":
            let asbdRate = try container.decode(CodableAudioStreamBasicDescription.self, forKey: .sampleRate)
            self = .setDeviceSampleRate(asbdRate)
        case "setDeviceBitDepth":
            let asbdBits = try container.decode(CodableAudioStreamBasicDescription.self, forKey: .bitDepth)
            self = .setDeviceBitDepth(asbdBits)
        case "setCurrentToDetected":
            self = .setCurrentToDetected
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Invalid request type")
        }
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        
        switch self {
        case .refresh:
            try container.encode("refresh", forKey: .type)
        case .toggleAutoSwitching:
            try container.encode("toggleAutoSwitching", forKey: .type)
        case .toggleBitDepthDetection:
            try container.encode("toggleBitDepthDetection", forKey: .type)
        case .setDeviceSampleRate(let asbdRate):
            try container.encode("setDeviceSampleRate", forKey: .type)
            try container.encode(asbdRate, forKey: .sampleRate)
        case .setDeviceBitDepth(let asbdBits):
            try container.encode("setDeviceBitDepth", forKey: .type)
            try container.encode(asbdBits, forKey: .bitDepth)
        case .setCurrentToDetected:
            try container.encode("setCurrentToDetected", forKey: .type)
        }
    }
}

struct ClientMessage: Codable, CustomStringConvertible {
    let request: ClientRequest
    let timeStamp: String
    
    var description: String {
        return "ClientMessage(request: \(request)), timeStamp: \(timeStamp)"
    }
}
