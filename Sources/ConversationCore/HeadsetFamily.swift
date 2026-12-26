public enum HeadsetFamily: String, Codable, Sendable {
    case airPods, other

    public init(bluetoothVendor: UInt16, product: UInt16) {
        guard bluetoothVendor == 0x004C else { self = .other; return }
        // Apple CoreTypes: public.bluetooth-vendor-product-id for AirPods, Pro and Max.
        switch product {
        case 0x2002, 0x200F, 0x2013, 0x2019, 0x201B, 0x201C, 0x201E, 0x2020, 0x2030, 0x2036,
             0x200E, 0x2014, 0x2024, 0x2027, 0x200A, 0x201F, 0x202D:
            self = .airPods
        default:
            self = .other
        }
    }

    public static func supportsConversation(_ first: Self?, _ second: Self?) -> Bool {
        first == .airPods && second == .airPods
    }
}
