//
//  MenuView.swift
//  LosslessSwitcher
//
//  Created by Vincent Neo on 23/6/25.
//

import SwiftUI

struct MenuView: View {
    
    @EnvironmentObject private var outputDevices: OutputDevices
    @EnvironmentObject private var defaults: Defaults
    
    var body: some View {
        VStack {
            ContentView()
            
            Divider()

            Button {
                outputDevices.setCurrentToDetected()
            } label: {
                Text("Set Current to Detected")
            }
            .disabled(outputDevices.detectedSampleRate == nil)
            
            Button {
                defaults.userPreferIconStatusBarItem.toggle()
            } label: {
                Text(defaults.statusBarItemTitle)
            }
            
            Button {
                defaults.userPreferAutoSwitch.toggle()
            } label: {
                HStack {
                    Text("Auto Switching")
                    if defaults.userPreferAutoSwitch {
                        Image(systemName: "checkmark")
                    }
                }
            }
            
            Button {
                defaults.userPreferBitDepthDetection.toggle()
            } label: {
                HStack {
                    Text("Bit Depth Switching")
                    if defaults.userPreferBitDepthDetection {
                        Image(systemName: "checkmark")
                    }
                }
            }
            
            Button {
                defaults.userPreferSampleRateMultiples.toggle()
            } label: {
                HStack {
                    Text("Prefer Closest Sample Rate Multiple")
                    if defaults.userPreferSampleRateMultiples {
                        Image(systemName: "checkmark")
                    }
                }
            }
            
            Menu {
                ForEach(outputDevices.sampleRatesForCurrentBitDepth.indices, id: \.self) { index in
                    let format = outputDevices.sampleRatesForCurrentBitDepth[index]
                    Button {
                        outputDevices.manualSetFormat(format)
                    } label: {
                        Text(String(format: "%.1f kHz", format.mSampleRate / 1000))
                        if format.mSampleRate / 1000 == outputDevices.currentSampleRate {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            } label: {
                Text("Set Rate")
            }
            .disabled(outputDevices.sampleRatesForCurrentBitDepth.isEmpty)
            
            Menu {
                ForEach(outputDevices.bitDepthsForCurrentSampleRate.indices, id: \.self) { index in
                    let format = outputDevices.bitDepthsForCurrentSampleRate[index]
                    Button {
                        outputDevices.manualSetFormat(format)
                    } label: {
                        Text("\(format.mBitsPerChannel) bit")
                        if Int(format.mBitsPerChannel) == outputDevices.currentBitDepth {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            } label: {
                Text("Set Bit Depth")
            }
            .disabled(outputDevices.bitDepthsForCurrentSampleRate.isEmpty)
            
            Menu {
                Button {
                    outputDevices.selectedOutputDevice = nil
                    defaults.selectedDeviceUID = nil
                } label: {
                    if outputDevices.selectedOutputDevice == nil {
                        Image(systemName: "checkmark")
                    }
                    Text("Default Device")
                }

                ForEach(outputDevices.outputDevices, id: \.uid) { device in
                    Button {
                        outputDevices.selectedOutputDevice = device
                        defaults.selectedDeviceUID = device.uid
                    } label: {
                        Text(device.name)
                        if outputDevices.selectedOutputDevice?.uid == device.uid {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            } label: {
                Text("Selected Device")
            }
            
            Menu {
                Text("Version - \(currentVersion)")
                Text("Build - \(currentBuild)")
            } label: {
                Text("About")
            }
            
            Menu {
                Button("Select Script...") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = true
                    panel.canChooseDirectories = false
                    panel.allowsMultipleSelection = false
                    panel.message = "Select a script that should be invoked when sample rate changes."
                    
                    panel.begin { response in
                        let path = panel.url?.path
                        DispatchQueue.main.async { [weak defaults] in
                            defaults?.shellScriptPath = path
                        }
                    }
                }
                
                Button("Clear Selection") {
                    defaults.shellScriptPath = nil
                }
                
                Text(defaults.shellScriptPath ?? "No selection")
                
            } label: {
                Text("Scripting")
            }
            
            Button {
                NSApp.terminate(self)
            } label: {
                Text("Quit LosslessSwitcher")
            }
        }
    }
}
