import Foundation

public enum Shell {
    /// Quotes a text for a POSIX shell
    public static func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Splits options into words like a shell, but replaces no variables and runs nothing
    public static func split(_ text: String) throws -> [String] {
        var words: [String] = [], word = "", inWord = false, quoteMark: Character?, escaped = false
        for c in text {
            if escaped { word.append(c); escaped = false; continue }
            if let mark = quoteMark {
                if c == mark { quoteMark = nil } else if c == "\\" && mark == "\"" { escaped = true } else { word.append(c) }
            } else if c == "'" || c == "\"" { quoteMark = c; inWord = true
            } else if c == "\\" { escaped = true; inWord = true
            } else if c == " " || c == "\t" { if inWord { words.append(word); word = ""; inWord = false }
            } else { word.append(c); inWord = true }
        }
        if quoteMark != nil || escaped { throw DeployError("A quotation mark is not closed.") }
        if inWord { words.append(word) }
        return words
    }

    /// Lines that assign values to variables of a shell script
    static func assignments(_ values: [(String, String)]) -> String {
        values.map { "\($0.0)=\(quote($0.1))\n" }.joined()
    }

    static func base64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
}
