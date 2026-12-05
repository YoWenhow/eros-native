public enum AppAccentColor: Codable, Equatable, Sendable {
    public enum Preset: String, Codable, CaseIterable, Sendable {
        case systemBlue, mint, teal, cyan, indigo, purple, pink, orange, green, burgundy

        public static let burgundyRGB: UInt32 = 0x5C0D11
    }

    case preset(Preset)
    case custom(UInt32)

    private enum CodingKeys: String, CodingKey { case preset, rgb }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let rgb = try values.decodeIfPresent(UInt32.self, forKey: .rgb) {
            guard rgb <= 0xFFFFFF, !values.contains(.preset) else { throw AppError.invalidInput }
            self = .custom(rgb)
        } else {
            self = .preset(try values.decode(Preset.self, forKey: .preset))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .preset(let preset):
            try values.encode(preset, forKey: .preset)
        case .custom(let rgb):
            guard rgb <= 0xFFFFFF else { throw AppError.invalidInput }
            try values.encode(rgb, forKey: .rgb)
        }
    }
}
