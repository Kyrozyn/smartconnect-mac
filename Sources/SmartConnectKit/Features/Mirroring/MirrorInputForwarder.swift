import Foundation

// MARK: - Service 16 wire payloads

private struct InputEnvelope<Body: Encodable & Sendable>: Encodable, Sendable {
    let cmd: Int
    let data: Body
    let messageId: Int64 = 0
    let instanceId: Int64 = 0
}

private struct RequestCapBody: Encodable, Sendable {
    let ver = 1
    let displayId: Int64
    /// Bit 1 = keyboard, bit 2 = mouse.
    let caps = 3
}

private struct MouseMoveBody: Encodable, Sendable {
    let displayId: Int64
    let x: Int
    let y: Int
}

private struct MouseButtonBody: Encodable, Sendable {
    let displayId: Int64
    /// 1 = left, 2 = middle, 3 = right, 4 = vertical wheel.
    let key: Int
    let x: Int
    let y: Int
    let down: Bool
}

private struct KeyBody: Encodable, Sendable {
    let displayId: Int64
    let flags: Int
    let key: Int
    let down: Bool
    let metaState = 0
}

private struct TextCommittedBody: Encodable, Sendable {
    let displayId: Int64
    let text: String
}

// MARK: - Input Forwarder

/// Encodes PC → phone mouse, scroll, keyboard and Android navigation inputs on Service 16
/// (docs/protocol/mirroring.md#service-16-input).
public enum MirrorInputForwarder: Sendable {
    public static let flagE0 = 0x100
    public static let flagAndroidKey = 0x1000

    public enum AndroidKeyCode: Int, Sendable {
        case home = 3
        case back = 4
        case appSwitch = 187
    }

    public static func requestCapabilities(displayId: Int64, on link: any PhoneLink) async throws(TransportError) {
        try await link.send(.input, InputEnvelope(cmd: 1, data: RequestCapBody(displayId: displayId)))
    }

    public static func sendMouseMove(displayId: Int64, x: Int, y: Int,
                                     on link: any PhoneLink) async throws(TransportError)
    {
        try await link.send(.input, InputEnvelope(cmd: 4, data: MouseMoveBody(displayId: displayId, x: x, y: y)))
    }

    public static func sendMouseButton(displayId: Int64, button: Int, x: Int, y: Int, down: Bool,
                                       on link: any PhoneLink) async throws(TransportError)
    {
        try await link.send(.input, InputEnvelope(cmd: 5, data: MouseButtonBody(displayId: displayId, key: button,
                                                                                  x: x, y: y, down: down)))
    }

    public static func sendKey(displayId: Int64, keyCode: Int, flags: Int, down: Bool,
                               on link: any PhoneLink) async throws(TransportError)
    {
        try await link.send(.input, InputEnvelope(cmd: 3, data: KeyBody(displayId: displayId, flags: flags,
                                                                          key: keyCode, down: down)))
    }

    public static func sendText(displayId: Int64, text: String,
                                on link: any PhoneLink) async throws(TransportError)
    {
        try await link.send(.input, InputEnvelope(cmd: 7, data: TextCommittedBody(displayId: displayId, text: text)))
    }

    public static func sendAndroidKey(displayId: Int64, keycode: AndroidKeyCode,
                                      on link: any PhoneLink) async throws(TransportError)
    {
        try await sendKey(displayId: displayId, keyCode: keycode.rawValue, flags: flagAndroidKey, down: true, on: link)
        try await sendKey(displayId: displayId, keyCode: keycode.rawValue, flags: flagAndroidKey, down: false, on: link)
    }

    /// Maps a macOS virtual key code (`NSEvent.keyCode`) to a PC/AT Set-1 scancode and `flags`.
    public static func macKeyCodeToATScancode(_ keyCode: UInt16) -> (key: Int, flags: Int)? {
        switch keyCode {
        // Letters (US ANSI virtual keycodes)
        case 0x00: (0x1E, 0) // A
        case 0x0B: (0x30, 0) // B
        case 0x08: (0x2E, 0) // C
        case 0x02: (0x20, 0) // D
        case 0x0E: (0x12, 0) // E
        case 0x03: (0x21, 0) // F
        case 0x05: (0x22, 0) // G
        case 0x04: (0x23, 0) // H
        case 0x22: (0x17, 0) // I
        case 0x26: (0x24, 0) // J
        case 0x28: (0x25, 0) // K
        case 0x25: (0x26, 0) // L
        case 0x2E: (0x32, 0) // M
        case 0x2D: (0x31, 0) // N
        case 0x1F: (0x18, 0) // O
        case 0x23: (0x19, 0) // P
        case 0x0C: (0x10, 0) // Q
        case 0x0F: (0x13, 0) // R
        case 0x01: (0x1F, 0) // S
        case 0x11: (0x14, 0) // T
        case 0x20: (0x16, 0) // U
        case 0x09: (0x2F, 0) // V
        case 0x0D: (0x11, 0) // W
        case 0x07: (0x2D, 0) // X
        case 0x10: (0x15, 0) // Y
        case 0x06: (0x2C, 0) // Z

        // Top-row digits
        case 0x12: (0x02, 0) // 1
        case 0x13: (0x03, 0) // 2
        case 0x14: (0x04, 0) // 3
        case 0x15: (0x05, 0) // 4
        case 0x17: (0x06, 0) // 5
        case 0x16: (0x07, 0) // 6
        case 0x1A: (0x08, 0) // 7
        case 0x1C: (0x09, 0) // 8
        case 0x19: (0x0A, 0) // 9
        case 0x1D: (0x0B, 0) // 0

        // Punctuation & whitespace
        case 0x24: (0x1C, 0) // Return
        case 0x30: (0x0F, 0) // Tab
        case 0x31: (0x39, 0) // Space
        case 0x33: (0x0E, 0) // Delete (Backspace)
        case 0x35: (0x01, 0) // Escape
        case 0x1B: (0x0C, 0) // -
        case 0x18: (0x0D, 0) // =
        case 0x21: (0x1A, 0) // [
        case 0x1E: (0x1B, 0) // ]
        case 0x2A: (0x2B, 0) // \
        case 0x29: (0x27, 0) // ;
        case 0x27: (0x28, 0) // '
        case 0x32: (0x29, 0) // `
        case 0x2B: (0x33, 0) // ,
        case 0x2F: (0x34, 0) // .
        case 0x2C: (0x35, 0) // /

        // Modifiers
        case 0x38: (0x2A, 0)      // Left Shift
        case 0x3C: (0x36, 0)      // Right Shift
        case 0x3B: (0x1D, 0)      // Left Control
        case 0x3E: (0x1D, flagE0) // Right Control
        case 0x3A: (0x38, 0)      // Left Option/Alt
        case 0x3D: (0x38, flagE0) // Right Option/Alt
        case 0x37: (0x5B, flagE0) // Left Command -> Super_L
        case 0x36: (0x5C, flagE0) // Right Command -> Super_R
        case 0x39: (0x3A, 0)      // Caps Lock

        // Navigation
        case 0x7B: (0x4B, flagE0) // Left
        case 0x7C: (0x4D, flagE0) // Right
        case 0x7E: (0x48, flagE0) // Up
        case 0x7D: (0x50, flagE0) // Down
        case 0x73: (0x47, flagE0) // Home
        case 0x77: (0x4F, flagE0) // End
        case 0x74: (0x49, flagE0) // Page Up
        case 0x79: (0x51, flagE0) // Page Down
        case 0x75: (0x53, flagE0) // Forward Delete
        case 0x72: (0x52, flagE0) // Help / Insert

        // Function keys
        case 0x7A: (0x3B, 0) // F1
        case 0x78: (0x3C, 0) // F2
        case 0x63: (0x3D, 0) // F3
        case 0x76: (0x3E, 0) // F4
        case 0x60: (0x3F, 0) // F5
        case 0x61: (0x40, 0) // F6
        case 0x62: (0x41, 0) // F7
        case 0x64: (0x42, 0) // F8
        case 0x65: (0x43, 0) // F9
        case 0x6D: (0x44, 0) // F10
        case 0x67: (0x57, 0) // F11
        case 0x6F: (0x58, 0) // F12

        // Keypad
        case 0x4C: (0x1C, flagE0) // KP Enter
        case 0x4B: (0x35, flagE0) // KP Divide
        case 0x43: (0x37, 0)      // KP Multiply
        case 0x4E: (0x4A, 0)      // KP Minus
        case 0x45: (0x4E, 0)      // KP Plus
        case 0x41: (0x53, 0)      // KP Decimal
        case 0x52: (0x52, 0)      // KP 0
        case 0x53: (0x4F, 0)      // KP 1
        case 0x54: (0x50, 0)      // KP 2
        case 0x55: (0x51, 0)      // KP 3
        case 0x56: (0x4B, 0)      // KP 4
        case 0x57: (0x4C, 0)      // KP 5
        case 0x58: (0x4D, 0)      // KP 6
        case 0x59: (0x47, 0)      // KP 7
        case 0x5B: (0x48, 0)      // KP 8
        case 0x5C: (0x49, 0)      // KP 9
        default: nil
        }
    }
}
