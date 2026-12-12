//
//  OutputDevices.swift
//  Quality
//
//  Created by Vincent Neo on 20/4/22.
//

import Combine
import Foundation
import SimplyCoreAudio
import CoreAudioTypes
import MediaRemoteAdapter

class OutputDevices: ObservableObject {
    @Published var selectedOutputDevice: AudioDevice? // auto if nil
    @Published var defaultOutputDevice: AudioDevice?
    @Published var outputDevices = [AudioDevice]()
    @Published var currentSampleRate: Float64?
    @Published var currentBitDepth: Int?
    // Detected = the supported format nearest to what Music is playing (same units as current: kHz).
    @Published var detectedSampleRate: Float64?
    @Published var detectedBitDepth: Int?
    private var detectedFormat: AudioStreamBasicDescription?
    // Formats the device supports that share the current format's flags.
    @Published var sampleRatesForCurrentBitDepth: [AudioStreamBasicDescription] = []
    @Published var bitDepthsForCurrentSampleRate: [AudioStreamBasicDescription] = []
    @Published var enableBitDepthDetection = Defaults.shared.userPreferBitDepthDetection
    @Published var enableAutoSwitch = Defaults.shared.userPreferAutoSwitch
    private var enableAutoSwitchCancellable: AnyCancellable?
    private var bitDepthReapplyCancellable: AnyCancellable?
    // Set by a manual format choice: auto switching leaves the device alone until the next track starts.
    // Only read and written on processQueue; mirrored to isManualOverrideActive on main for the UI.
    private var manualOverride = false {
        didSet {
            guard manualOverride != oldValue else { return }
            let isActive = manualOverride
            DispatchQueue.main.async { [weak self] in
                self?.isManualOverrideActive = isActive
            }
        }
    }
    @Published private(set) var isManualOverrideActive = false
    // The track the detected format was last recorded for. Only read and written on processQueue.
    private var detectedTrack: MediaTrack?
    
    private var enableBitDepthDetectionCancellable: AnyCancellable?
    
    private let coreAudio = SimplyCoreAudio()
    
    private var changesCancellable: AnyCancellable?
    private var defaultChangesCancellable: AnyCancellable?
    private var timerCancellable: AnyCancellable?
    private var outputSelectionCancellable: AnyCancellable?
    private var deviceFormatCancellable: AnyCancellable?
    
    private var consoleQueue = DispatchQueue(label: "consoleQueue", qos: .userInteractive)
    
    private var processQueue = DispatchQueue(label: "processQueue", qos: .userInitiated)
    
    private var previousSampleRate: Float64?
    private var previousBitDepth: Int?
    var trackAndSample = [MediaTrack : Float64]()
    var trackAndBitDepth = [MediaTrack : Int]()
    var previousTrack: MediaTrack?
    var currentTrack: MediaTrack?
    
    var timerActive = false
    var timerCalls = 0
    
    init() {
        self.outputDevices = self.coreAudio.allOutputDevices
        self.defaultOutputDevice = self.coreAudio.defaultOutputDevice
        self.getDeviceSampleRate()
        
        changesCancellable =
            NotificationCenter.default.publisher(for: .deviceListChanged).sink(receiveValue: { _ in
                self.outputDevices = self.coreAudio.allOutputDevices
            })
        
        defaultChangesCancellable =
            NotificationCenter.default.publisher(for: .defaultOutputDeviceChanged).sink(receiveValue: { _ in
                self.defaultOutputDevice = self.coreAudio.defaultOutputDevice
                self.getDeviceSampleRate()
            })
        
        outputSelectionCancellable = $selectedOutputDevice.sink(receiveValue: { _ in
            self.getDeviceSampleRate()
        })
        
        enableBitDepthDetectionCancellable = Defaults.shared.$userPreferBitDepthDetection.sink(receiveValue: { newValue in
            self.enableBitDepthDetection = newValue
        })
        
        enableAutoSwitchCancellable = Defaults.shared.$userPreferAutoSwitch
            .dropFirst()
            .sink(receiveValue: { [weak self] newValue in
                guard let self else { return }
                self.enableAutoSwitch = newValue
                // Turning auto switching back on applies what is currently playing right away.
                if newValue {
                    self.setCurrentToDetected()
                }
            })
        
        // Toggling Bit Depth Switching re-applies what is currently playing right away (with auto
        // switching on), instead of waiting for the next track. setCurrentToDetected() does its work
        // on processQueue, after the sink above has stored the new enableBitDepthDetection value.
        bitDepthReapplyCancellable = Defaults.shared.$userPreferBitDepthDetection
            .dropFirst()
            .sink(receiveValue: { [weak self] _ in
                guard let self, self.enableAutoSwitch else { return }
                self.processQueue.async {
                    guard !self.manualOverride else { return }
                    self.setCurrentToDetected()
                }
            })
        
        // Keep "current" in step with the output device's real format, including changes made
        // outside the app (e.g. Audio MIDI Setup). Delivered via the main queue, so this runs after
        // the device properties are stored and after upstream's own updates queued for the same change.
        deviceFormatCancellable = Publishers.Merge4(
            NotificationCenter.default.publisher(for: .deviceNominalSampleRateDidChange).map { _ in () },
            NotificationCenter.default.publisher(for: .streamPhysicalFormatDidChange).map { _ in () },
            $selectedOutputDevice.map { _ in () },
            $defaultOutputDevice.map { _ in () }
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            self?.refreshCurrentFromDevice()
        }

        
    }
    
    deinit {
        changesCancellable?.cancel()
        defaultChangesCancellable?.cancel()
        timerCancellable?.cancel()
        enableBitDepthDetectionCancellable?.cancel()
        //timer.upstream.connect().cancel()
    }
    
    func renewTimer() {
        if timerCancellable != nil { return }
        timerCancellable = Timer
            .publish(every: 2, on: .main, in: .default)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.timerCalls += 1
                if self.timerCalls >= 5 {
                    self.timerCalls = 0
                    self.timerCancellable?.cancel()
                    self.timerCancellable = nil
                }
                else {
                    self.processQueue.async {
                        self.switchLatestSampleRate()
                    }
                }
            }
    }
    
    func getDeviceSampleRate() {
        let defaultDevice = self.selectedOutputDevice ?? self.defaultOutputDevice
        guard let sampleRate = defaultDevice?.nominalSampleRate else { return }
        self.updateSampleRate(sampleRate, bitDepth: nil)
    }
    
    func getSampleRateFromAppleScript() -> Double? {
        let scriptContents = "tell application \"Music\" to get sample rate of current track"
        var error: NSDictionary?
        
        if let script = NSAppleScript(source: scriptContents) {
            let output = script.executeAndReturnError(&error).stringValue
            
            if let error = error {
                print("[APPLESCRIPT] - \(error)")
            }
            guard let output = output else { return nil }

            if output == "missing value" {
                return nil
            }
            else {
                return Double(output)
            }
        }
        
        return nil
    }
    
    func getAllStats() -> [CMPlayerStats] {
        var allStats = [CMPlayerStats]()
        
        do {
//            let musicLogs = try Console.getRecentEntries(type: .music)
            let coreAudioLogs = try Console.getRecentEntries(type: .coreAudio)
//            let coreMediaLogs = try Console.getRecentEntries(type: .coreMedia)
            
//            allStats.append(contentsOf: CMPlayerParser.parseMusicConsoleLogs(musicLogs))
//            if enableBitDepthDetection {
                allStats.append(contentsOf: CMPlayerParser.parseCoreAudioConsoleLogs(coreAudioLogs))
//            }
//            else {
//                allStats.append(contentsOf: CMPlayerParser.parseCoreMediaConsoleLogs(coreMediaLogs))
//            }

//            allStats.sort(by: {$0.priority > $1.priority})
            print("[getAllStats] \(allStats)")
        }
        catch {
            print("[getAllStats, error] \(error)")
        }
        
        return allStats
    }
    
    func switchLatestSampleRate(recursion: Bool = false) {
        let allStats = self.getAllStats()
        let defaultDevice = self.selectedOutputDevice ?? self.defaultOutputDevice
        
        if let first = allStats.first, let supported = defaultDevice?.nominalSampleRates {
            let sampleRate = Float64(first.sampleRate)
            let bitDepth = Int32(first.bitDepth)
            
            if sampleRate == 48000 && !recursion {
                processQueue.asyncAfter(deadline: .now() + 1) {
                    self.switchLatestSampleRate(recursion: true)
                }
            }
            
            let formats = self.getFormats(bestStat: first, device: defaultDevice!)!
            
            // https://stackoverflow.com/a/65060134
            var nearest = supported.min(by: {
                abs($0 - sampleRate) < abs($1 - sampleRate)
            })
            
            let nearestBitDepth = formats.min(by: {
                abs(Int32($0.mBitsPerChannel) - bitDepth) < abs(Int32($1.mBitsPerChannel) - bitDepth)
            })
            

            if Defaults.shared.userPreferSampleRateMultiples,
                let nearestSampleRate = nearest,
                nearestSampleRate != sampleRate {
                    
                    // Cast to Int for mathematically safe modulo operations
                    let sourceInt = Int(sampleRate)
                    let is44kFamily = sourceInt % 44100 == 0
                    let baseRate = is44kFamily ? 44100 : 48000
                    
                    // Filter supported rates to match the family AND be strictly less than the source
                    let familyRates = supported.filter {
                        Int($0) % baseRate == 0 && $0 < sampleRate
                    }
                    
                    // Fall back to the highest available matching rate
                    if let bestMatch = familyRates.max() {
                        nearest = bestMatch
                    }
                }
            
            let nearestFormat = formats.filter({
                $0.mSampleRate == nearest && $0.mBitsPerChannel == nearestBitDepth?.mBitsPerChannel
            })
            
            print("NEAREST FORMAT \(nearestFormat)")
            
            if let suitableFormat = nearestFormat.first {
                // This track already has a detection, and the supported rate for this reading is below the
                // current rate: the reading is probably not this track (e.g. the next track being prepared),
                // so ignore it entirely. Keyed on the detected track rather than previousTrack, because
                // MediaRemote sends several events per track change, which makes previousTrack == currentTrack
                // before the first check runs. Compared in kHz, converted the same way as currentSampleRate.
                if let currentTrack = self.currentTrack,
                   currentTrack == self.detectedTrack,
                   let currentSampleRate,
                   suitableFormat.mSampleRate / 1000 < currentSampleRate {
                    print("same track, current sample rate is higher")
                    return
                }
                self.detectedTrack = self.currentTrack
                self.updateDetectedFormat(suitableFormat)
                // Auto switching off, or a manual choice for this track: keep the detection, leave the device alone.
                guard enableAutoSwitch, !manualOverride else { return }
                if enableBitDepthDetection {
                    self.setFormats(device: defaultDevice, format: suitableFormat)
                }
                else if suitableFormat.mSampleRate != previousSampleRate { // bit depth disabled
                    defaultDevice?.setNominalSampleRate(suitableFormat.mSampleRate)
                }
                self.updateSampleRate(suitableFormat.mSampleRate, bitDepth: Int(suitableFormat.mBitsPerChannel))
                if let currentTrack = currentTrack {
                    self.trackAndSample[currentTrack] = suitableFormat.mSampleRate
                    self.trackAndBitDepth[currentTrack] = Int(suitableFormat.mBitsPerChannel)
                }
            }

//            if let nearest = nearest {
//                let nearestSampleRate = nearest.element
//                if nearestSampleRate != previousSampleRate {
//                    defaultDevice?.setNominalSampleRate(nearestSampleRate)
//                    self.updateSampleRate(nearestSampleRate)
//                    if let currentTrack = currentTrack {
//                        self.trackAndSample[currentTrack] = nearestSampleRate
//                    }
//                }
//            }
        }
        else if !recursion {
            processQueue.asyncAfter(deadline: .now() + 1) {
                self.switchLatestSampleRate(recursion: true)
            }
        }
        else {
//                print("cache \(self.trackAndSample)")
            if self.currentTrack == self.previousTrack {
                print("same track, ignore cache")
                return
            }
//            if let currentTrack = currentTrack, let cachedSampleRate = trackAndSample[currentTrack] {
//                print("using cached data")
//                if cachedSampleRate != previousSampleRate {
//                    defaultDevice?.setNominalSampleRate(cachedSampleRate)
//                    self.updateSampleRate(cachedSampleRate)
//                }
//            }
        }

    }
    
    func getFormats(bestStat: CMPlayerStats, device: AudioDevice) -> [AudioStreamBasicDescription]? {
        // new sample rate + bit depth detection route
        let streams = device.streams(scope: .output)
        let availableFormats = streams?.first?.availablePhysicalFormats?.compactMap({$0.mFormat})
        return availableFormats
    }
    
    func setFormats(device: AudioDevice?, format: AudioStreamBasicDescription?) {
        guard let device, let format else { return }
        let streams = device.streams(scope: .output)
        if streams?.first?.physicalFormat != format {
            streams?.first?.physicalFormat = format
        }
    }
    
    /// Read the active output device's physical format into the current values,
    /// and the formats available alongside it. Main queue only.
    func refreshCurrentFromDevice() {
        guard let device = selectedOutputDevice ?? defaultOutputDevice,
              let stream = device.streams(scope: .output)?.first,
              let format = stream.physicalFormat else { return }
        currentSampleRate = format.mSampleRate / 1000
        currentBitDepth = Int(format.mBitsPerChannel)
        
        let available = (stream.availablePhysicalFormats ?? [])
            .map { $0.mFormat }
            .filter { $0.mFormatFlags == format.mFormatFlags }
        sampleRatesForCurrentBitDepth = available.filter { $0.mBitsPerChannel == format.mBitsPerChannel }
        bitDepthsForCurrentSampleRate = available.filter { $0.mSampleRate == format.mSampleRate }
    }
    
    /// Apply a format the user picked (e.g. from the remote app) to the output device.
    func manualSetFormat(_ format: AudioStreamBasicDescription) {
        guard let device = selectedOutputDevice ?? defaultOutputDevice else { return }
        processQueue.async { [self] in
            self.manualOverride = true
            self.setFormats(device: device, format: format)
            self.updateSampleRate(format.mSampleRate, bitDepth: Int(format.mBitsPerChannel))
        }
    }
    
    func updateDetectedFormat(_ format: AudioStreamBasicDescription) {
        DispatchQueue.main.async { [self] in
            self.detectedFormat = format
            self.detectedSampleRate = format.mSampleRate / 1000
            self.detectedBitDepth = Int(format.mBitsPerChannel)
        }
    }

    /// Apply the last detected format to the output device, the same way auto switching does.
    func setCurrentToDetected() {
        guard let format = detectedFormat,
              let device = selectedOutputDevice ?? defaultOutputDevice else { return }
        processQueue.async { [self] in
            self.manualOverride = false
            if self.enableBitDepthDetection {
                self.setFormats(device: device, format: format)
            }
            else {
                device.setNominalSampleRate(format.mSampleRate)
            }
            self.updateSampleRate(format.mSampleRate, bitDepth: Int(format.mBitsPerChannel))
        }
    }

    func updateSampleRate(_ sampleRate: Float64, bitDepth: Int?) {
        self.previousSampleRate = sampleRate
        self.previousBitDepth = bitDepth
        DispatchQueue.main.async { [self] in
            let readableSampleRate = sampleRate / 1000
            self.currentSampleRate = readableSampleRate
            self.currentBitDepth = bitDepth
            
            let delegate = AppDelegate.instance
            
            if enableBitDepthDetection {
                if let bitDepth = bitDepth {
                    delegate?.statusItemTitle = String(format: "%.1f kHz / %d bit", readableSampleRate, bitDepth)
                } else {
                    delegate?.statusItemTitle = String(format: "%.1f kHz / ? bit", readableSampleRate)
                }
            } else {
                delegate?.statusItemTitle = String(format: "%.1f kHz", readableSampleRate)
            }
        }
        self.runUserScript(sampleRate, bitDepth: bitDepth)
    }
    
    func runUserScript(_ sampleRate: Float64, bitDepth: Int?) {
        guard let scriptPath = Defaults.shared.shellScriptPath else { return }
        let argumentSampleRate = String(Int(sampleRate))
        var arguments = [argumentSampleRate]
        
        // Add bit depth as second argument if available
        if let bitDepth = bitDepth {
            arguments.append(String(bitDepth))
        }
        
        Task.detached {
            let scriptURL = URL(fileURLWithPath: scriptPath)
            do {
                let task = try NSUserUnixTask(url: scriptURL)
                try await task.execute(withArguments: arguments)
            }
            catch {
                print("TASK ERR \(error)")
            }
        }
    }
    
    func trackDidChange(_ newTrack: TrackInfo) {
        self.previousTrack = self.currentTrack
        self.currentTrack = MediaTrack(trackInfo: newTrack)
        if self.previousTrack != self.currentTrack {
            self.renewTimer()
            // A new track ends any manual override (queued ahead of the switch below).
            processQueue.async { [unowned self] in
                self.manualOverride = false
            }
        }
        processQueue.async { [unowned self] in
            self.switchLatestSampleRate()
        }
    }
}
