//
//  MenuBarController.swift
//  LosslessSwitcher
//
//  Created by Vincent Neo on 18/6/25.
//

import Observation
import SwiftUI

@Observable
class MenuBarController {
    /// The app's one controller, so AppDelegate can reach the same OutputDevices instead of creating its own.
    private(set) static weak var shared: MenuBarController?
    
    @ObservationIgnored
    var outputDevices: OutputDevices!
    
    @ObservationIgnored
    private var mrController: MediaRemoteController!
    
    @ObservationIgnored
    private var networkServer: NetworkServer!
    
    init() {
        let outputDevices = OutputDevices()
        self.outputDevices = outputDevices
        self.mrController = MediaRemoteController(outputDevices: outputDevices)
        self.networkServer = NetworkServer(outputDevices)
        self.networkServer.startListener()
        MenuBarController.shared = self
    }
}
