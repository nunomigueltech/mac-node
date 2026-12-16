import Foundation

#if canImport(CoreWLAN)
    import CoreWLAN
#endif

struct WifiStatus: Encodable, Equatable {
    let rssiDbm: Int
    let noiseDbm: Int
    let transmitRateMbps: Double

    private enum CodingKeys: String, CodingKey {
        case rssiDbm = "rssi_dbm"
        case noiseDbm = "noise_dbm"
        case transmitRateMbps = "transmit_rate_mbps"
    }

    /// `nil` when there is no Wi-Fi interface or it is not associated (CoreWLAN then reports an RSSI of 0).
    static func readFromCoreWLAN() -> WifiStatus? {
        #if canImport(CoreWLAN)
            guard let wifiInterface = CWWiFiClient.shared().interface(), wifiInterface.rssiValue() != 0 else {
                return nil
            }
            return WifiStatus(
                rssiDbm: wifiInterface.rssiValue(),
                noiseDbm: wifiInterface.noiseMeasurement(),
                transmitRateMbps: wifiInterface.transmitRate()
            )
        #else
            return nil
        #endif
    }
}
