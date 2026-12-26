import Foundation

// The SF Symbol drawn in place of each folder emoji. Keyed by the emoji itself, so the keyword
// table in Emoji.swift stays the one place that decides what a folder looks like, and the synced
// records keep their format. No emoji is drawn anywhere: they're only the lookup key.
public extension Emoji {
    static func symbol(for emoji: String) -> String { symbols[emoji] ?? "folder" }

    internal static let symbols: [String: String] = [
        // the keyword table
        "🔪": "terminal", "⌨️": "keyboard", "⏱️": "stopwatch", "🌍": "globe.americas", "🌊": "water.waves", "☀️": "sun.max",
        "🌙": "moon.stars", "🛰️": "antenna.radiowaves.left.and.right", "🚀": "paperplane", "✉️": "envelope", "🧾": "scroll",
        "☑️": "checklist", "📅": "calendar", "📰": "newspaper", "🗂️": "square.stack.3d.up", "🔆": "light.max", "📷": "camera",
        "🎬": "film", "🎵": "music.note", "🔔": "bell", "🎮": "gamecontroller", "🤖": "cpu", "📈": "chart.line.uptrend.xyaxis",
        "🐰": "hare", "🦩": "bird", "🐦‍⬛": "bird", "🦟": "ant", "🪨": "mountain.2", "🕯️": "flame", "👓": "eyeglasses",
        "⚙️": "gearshape", "🔌": "powerplug", "🔧": "wrench.adjustable", "🎨": "paintpalette", "🖼️": "photo.artframe",
        "📐": "triangle", "🔩": "wrench.and.screwdriver", "📏": "ruler", "🧘": "figure.mind.and.body", "📦": "shippingbox",
        "🍜": "fork.knife", "🐻‍❄️": "snowflake", "🎓": "graduationcap", "📿": "circle.hexagongrid", "📟": "message",
        "🧍": "figure.stand", "🥤": "cup.and.saucer", "💓": "heart", "🌀": "hurricane", "🌡️": "thermometer.medium",
        "🏗️": "building.2", "♾️": "infinity", "🎲": "dice", "☁️": "cloud", "⬇️": "arrow.down.circle", "🧭": "safari",
        "🍞": "birthday.cake", "✝️": "cross", "🏷️": "tag", "⚫": "circle.fill", "📱": "iphone", "🖥️": "desktopcomputer",
        "💻": "laptopcomputer", "🧪": "flask", "📓": "book.closed", "🏠": "house", "🚲": "bicycle", "🌱": "leaf", "🐾": "pawprint",
        "🐙": "fish", "🔥": "flame", "💧": "drop", "🌬️": "wind", "🔑": "key", "🔍": "magnifyingglass", "🗄️": "cylinder.split.1x2",
        "📊": "chart.bar", "🛒": "cart", "📬": "tray", "📞": "phone", "🖨️": "printer", "🔋": "battery.100",
        "🧲": "bolt.horizontal", "⌚": "applewatch", "✏️": "pencil", "🏆": "trophy", "🚩": "flag", "🥚": "oval",
        // a folder no keyword matches
        "🪚": "hammer", "🔬": "scope", "🔭": "binoculars", "📎": "paperclip", "🧷": "pin", "🧵": "line.diagonal", "🪵": "tree",
        "🧱": "square.grid.3x2", "🔦": "flashlight.on.fill", "💡": "lightbulb", "📡": "dot.radiowaves.left.and.right",
        "🛠️": "hammer", "⚗️": "testtube.2", "⌛": "hourglass", "🪙": "centsign.circle", "🎛️": "dial.medium",
        "🎚️": "slider.vertical.3", "📻": "radio", "🪛": "screwdriver", "🧰": "case", "📁": "folder", "🌲": "tree", "🌵": "sun.dust",
        "🍄": "umbrella", "🪴": "camera.macro", "❄️": "snowflake", "⚡": "bolt", "🌑": "moon.fill", "🌕": "moon.circle",
        "🦀": "ladybug", "🐢": "tortoise", "🦉": "bird", "🐋": "fish", "🦊": "pawprint", "🐻": "teddybear", "🐚": "fossil.shell",
        "🪶": "pencil.line", "🍋": "drop.halffull", "🍎": "apple.logo", "🫐": "circle.grid.2x2", "🧊": "cube", "🏔️": "mountain.2",
        "⛺": "tent", "🛶": "ferry", "⛵": "sailboat", "♟️": "checkerboard.rectangle", "🎯": "target", "🎹": "pianokeys",
        "🥁": "metronome", "🎸": "guitars",
        // not in the tables, but a synced tab can carry it
        "∞": "infinity",
    ]
}
