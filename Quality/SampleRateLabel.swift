//
//  SampleRateLabel.swift
//  LosslessSwitcher
//
//  Created by Vincent Neo on 23/6/25.
//

import SwiftUI

struct SampleRateLabel: View {
    @EnvironmentObject private var outputDevices: OutputDevices
    
    // Current and Detected, e.g. "C:96/24 | D:44.1" (detected bit depth added when Bit Depth Switching is on).
    private var title: String {
        let currentBitDepth = outputDevices.currentBitDepth ?? 0
        var title = "C:\(kHzString(outputDevices.currentSampleRate))/\(currentBitDepth) | D:\(kHzString(outputDevices.detectedSampleRate))"
        if outputDevices.enableBitDepthDetection {
            title += "/\(outputDevices.detectedBitDepth ?? 0)"
        }
        return title
    }
    
    /// kHz without a decimal point for whole values ("96"), one decimal otherwise ("44.1"), "0" when unknown.
    private func kHzString(_ kHz: Float64?) -> String {
        guard let kHz, kHz >= 1 else { return "0" }
        if floor(kHz) == kHz {
            return String(format: "%.0f", kHz)
        }
        return String(format: "%.1f", kHz)
    }
    
    var body: some View {
        Text(title)
    }
}
