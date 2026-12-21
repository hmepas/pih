import AppKit
import UniformTypeIdentifiers

func pasteImage(from clipboard: NSPasteboard) {
    for item in clipboard.pasteboardItems ?? [] {
        for type in item.types where UTType(type.rawValue)?.conforms(to: .image) == true {
            guard let data = item.data(forType: type) else { continue }
            let png: Data
            if type == .png {
                png = data
            } else {
                guard let converted = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) else { continue }
                png = converted
            }
            let name = "paste-\(UUID().uuidString.lowercased()).png"
            do {
                try png.write(to: URL(fileURLWithPath: name), options: .atomic)
                print(name)
            } catch {
                fputs("pih: \(error.localizedDescription)\n", stderr)
            }
            return
        }
    }
    fputs("pih: no image in clipboard\n", stderr)
}

func run() -> Int32 {
    var original = termios()
    guard tcgetattr(STDIN_FILENO, &original) == 0 else {
        fputs("pih: stdin must be a terminal\n", stderr)
        return 1
    }
    var input = original
    // Read Ctrl-V and Ctrl-C as bytes, but keep normal newline output.
    cfmakeraw(&input)
    input.c_oflag = original.c_oflag
    guard tcsetattr(STDIN_FILENO, TCSANOW, &input) == 0 else {
        perror("pih: tcsetattr")
        return 1
    }
    defer { _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &original) }

    print("Ctrl-V: save clipboard image  Ctrl-C: exit")
    fflush(stdout)
    var key: UInt8 = 0
    while true {
        switch read(STDIN_FILENO, &key, 1) {
        case 1:
            if key == 0x03 { return 130 }
            if key == 0x16 {
                pasteImage(from: .general)
                fflush(stdout)
            }
        case 0: return 0
        case -1 where errno == EINTR: continue
        default:
            perror("pih: read")
            return 1
        }
    }
}

exit(run())
