import Foundation

// MARK: - Detection & Cleaning

/// Detect Claude Code output and clean it.
/// Three detection paths:
///   Path A: Many lines have trailing space padding → strip trailing + leading 2-space
///   Path B: Consistent leading 2-space pattern → strip leading 2-space only
///   Path C: Neither A nor B, but a box-drawing table is present → convert the
///           tables only and leave every other line exactly as copied
/// Paths A and B strip first, then convert box tables, then unwrap paragraphs.
/// Box tables become one bullet line per data row (see `convertBoxTables`).
func cleanClaudeOutput(_ text: String) -> String? {
    let lines = text.components(separatedBy: "\n")
    guard lines.count >= 3 else { return nil }

    let hasPadding = hasTrailingSpacePadding(lines)
    let hasLeading = hasLeadingTwoSpacePattern(lines)

    guard hasPadding || hasLeading else {
        // Path C: tables only
        let converted = convertBoxTables(lines).lines.joined(separator: "\n")
        return converted != text ? converted : nil
    }

    // Path A: infer terminal width from padded line lengths (all same width)
    var terminalWidth: Int? = nil
    if hasPadding {
        let paddedLengths = lines.filter { !$0.isEmpty }.map { $0.count }
        if let maxLen = paddedLengths.max(), maxLen > 0 {
            terminalWidth = maxLen
        }
    }

    let stripped = lines.map { line -> String in
        var s = line

        // Path A: strip trailing spaces
        if hasPadding {
            if let last = s.lastIndex(where: { $0 != " " }) {
                s = String(s[...last])
            } else if !s.isEmpty {
                s = ""
            }
        }

        // Both paths: strip leading 2 spaces
        if s.hasPrefix("  ") {
            s = String(s.dropFirst(2))
        }

        return s
    }

    let tables = convertBoxTables(stripped)
    let unwrapped = unwrapParagraphLines(tables.lines.joined(separator: "\n"),
                                         terminalWidth: terminalWidth,
                                         noJoinOnto: tables.tableLines)

    return unwrapped != text ? unwrapped : nil
}

// MARK: - Box-Drawing Tables

/// One parsed line of a box-drawing table.
enum BoxLine {
    /// Rule line such as `├────┼────┤`. `kind` is its first character.
    case border(kind: Character, junctions: Int)
    /// Content line such as `│ a │ b │`, split into trimmed cells.
    case row([String])
}

/// Parse a line as a box table border or row; nil for anything else.
func parseBoxLine(_ line: String) -> BoxLine? {
    let t = line.trimmingCharacters(in: .whitespaces)
    guard let first = t.first else { return nil }

    if "┌╭├└╰".contains(first) && t.allSatisfy({ "─┬┼┴┐┤┘╮╯┌╭├└╰".contains($0) }) {
        return .border(kind: first, junctions: t.filter { "┬┼┴".contains($0) }.count)
    }
    if t.count >= 2 && first == "│" && t.last == "│" {
        let cells = t.dropFirst().dropLast()
            .split(separator: "│", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return .row(cells)
    }
    return nil
}

/// Convert box-drawing tables outside ``` fences into one bullet per data row:
///   `• {first cell}: {header2} {cell2}, {header3} {cell3}, ...`
/// A table is a maximal run of consecutive border/row lines. It is converted
/// only when every row has the same cell count (≥2), the run has a border line,
/// and every border has one junction (┬ ┼ ┴) per column gap. Single-column
/// frames and two-pane frames such as the Claude Code welcome box stay as-is.
/// Returns the new lines and the indices of lines that belong to a table
/// (generated bullets and unconverted box lines); unwrapping never joins
/// another line onto them.
func convertBoxTables(_ lines: [String]) -> (lines: [String], tableLines: Set<Int>) {
    var out: [String] = []
    var tableLines = Set<Int>()
    var inCodeBlock = false
    var i = 0

    while i < lines.count {
        let line = lines[i]
        if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
            inCodeBlock.toggle()
        }
        guard !inCodeBlock, parseBoxLine(line) != nil else {
            out.append(line)
            i += 1
            continue
        }

        var run: [BoxLine] = []
        var j = i
        while j < lines.count, let parsed = parseBoxLine(lines[j]) {
            run.append(parsed)
            j += 1
        }

        let indent = String(line.prefix { $0 == " " || $0 == "\t" })
        let converted = tableBullets(run)?.map { indent + $0 } ?? Array(lines[i..<j])
        for l in converted {
            tableLines.insert(out.count)
            out.append(l)
        }
        i = j
    }

    return (out, tableLines)
}

/// Bullet lines for one run of box lines, or nil if the run is not a table.
func tableBullets(_ run: [BoxLine]) -> [String]? {
    var columns: Int? = nil
    var hasBorder = false
    var separators = 0
    for item in run {
        switch item {
        case .border(let kind, _):
            hasBorder = true
            if kind == "├" { separators += 1 }
        case .row(let cells):
            if let n = columns, n != cells.count { return nil }
            columns = cells.count
        }
    }
    guard let n = columns, n >= 2, hasBorder else { return nil }
    for case .border(_, let junctions) in run where junctions != n - 1 { return nil }

    // Group consecutive row lines, remembering the border that closes each group.
    var groups: [(rows: [[String]], closedBy: Character?)] = []
    var current: [[String]] = []
    for item in run {
        switch item {
        case .row(let cells):
            current.append(cells)
        case .border(let kind, _):
            if !current.isEmpty { groups.append((current, kind)) }
            current = []
        }
    }
    if !current.isEmpty { groups.append((current, nil)) }

    // Header only when the run starts at the top border and the first row
    // group is closed by a ├ separator (a mid-table copy has no header).
    var header: [String]? = nil
    var dataGroups = groups[...]
    if case .border(let kind, _)? = run.first, "┌╭".contains(kind),
       run.count > 1, case .row = run[1],
       groups.first?.closedBy == "├" {
        header = mergeRowLines(groups[0].rows, columns: n)
        dataGroups = groups.dropFirst()
    }

    // Claude Code wraps long cells onto extra │ lines and separates every row
    // with ├. With ≥2 separators, all lines between borders form one row.
    let rows: [[String]] = separators >= 2
        ? dataGroups.map { mergeRowLines($0.rows, columns: n) }
        : dataGroups.flatMap { $0.rows }

    let bullets = rows.compactMap { formatTableRow($0, header: header) }
    return bullets.isEmpty ? nil : bullets
}

/// Join the non-empty fragments of each column with a single space.
func mergeRowLines(_ rows: [[String]], columns: Int) -> [String] {
    (0..<columns).map { c in
        rows.map { $0[c] }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// `• {c1}: {h2} {c2}, {h3} {c3}`; header names are omitted for 2-column
/// tables and when there is no header. Empty cells are skipped.
func formatTableRow(_ cells: [String], header: [String]?) -> String? {
    var parts: [String] = []
    for c in 1..<cells.count where !cells[c].isEmpty {
        if cells.count > 2, let name = header?[c], !name.isEmpty {
            parts.append("\(name) \(cells[c])")
        } else {
            parts.append(cells[c])
        }
    }
    let rest = parts.joined(separator: ", ")
    let first = cells[0]
    if first.isEmpty { return rest.isEmpty ? nil : "• \(rest)" }
    return rest.isEmpty ? "• \(first)" : "• \(first): \(rest)"
}

// MARK: - Path A: Trailing Space Padding

/// 50%+ of non-empty lines have ≥3 trailing spaces.
/// Normal text never has this — unique to terminal copy.
func hasTrailingSpacePadding(_ lines: [String]) -> Bool {
    var paddedCount = 0
    var nonEmptyCount = 0

    for line in lines {
        guard !line.isEmpty else { continue }
        nonEmptyCount += 1

        if let lastNonSpace = line.lastIndex(where: { $0 != " " }) {
            let trailingSpaces = line.distance(from: lastNonSpace, to: line.endIndex) - 1
            if trailingSpaces >= 3 {
                paddedCount += 1
            }
        } else {
            // All-space line
            paddedCount += 1
        }
    }

    guard paddedCount >= 3 else { return false }
    return Double(paddedCount) / Double(max(nonEmptyCount, 1)) >= 0.5
}

// MARK: - Post-Processing: Paragraph Unwrapping

/// Terminal display width of a string, counting CJK characters as 2 columns.
func displayWidth(_ s: String) -> Int {
    var w = 0
    for scalar in s.unicodeScalars {
        let v = scalar.value
        // CJK Unified Ideographs, Hangul Syllables, CJK Compatibility,
        // Fullwidth Forms, CJK Ext-A/B, Katakana/Hiragana, CJK Symbols
        if (0x1100...0x115F).contains(v)   // Hangul Jamo
            || (0x2E80...0x303E).contains(v)  // CJK Radicals, Kangxi, CJK Symbols
            || (0x3041...0x33BF).contains(v)  // Hiragana, Katakana, CJK Compat
            || (0x3400...0x4DBF).contains(v)  // CJK Ext-A
            || (0x4E00...0x9FFF).contains(v)  // CJK Unified Ideographs
            || (0xA960...0xA97F).contains(v)  // Hangul Jamo Ext-A
            || (0xAC00...0xD7AF).contains(v)  // Hangul Syllables
            || (0xF900...0xFAFF).contains(v)  // CJK Compat Ideographs
            || (0xFE30...0xFE4F).contains(v)  // CJK Compat Forms
            || (0xFF01...0xFF60).contains(v)  // Fullwidth Forms
            || (0xFFE0...0xFFE6).contains(v)  // Fullwidth Signs
            || (0x20000...0x2FA1F).contains(v) // CJK Ext-B + Compat Supplement
        {
            w += 2
        } else {
            w += 1
        }
    }
    return w
}

/// Join terminal-wrapped lines back into paragraphs.
/// Uses display width (CJK=2) to determine if a line was terminal-wrapped.
/// When terminal width is known (from Path A padding), uses that as threshold.
/// Otherwise falls back to display width ≥ 60.
/// Lines whose indices are in `noJoinOnto` never take the following line.
func unwrapParagraphLines(_ text: String, terminalWidth: Int? = nil,
                          noJoinOnto: Set<Int> = []) -> String {
    let lines = text.components(separatedBy: "\n")
    guard lines.count >= 2 else { return text }

    // Threshold: if terminal width is known, a wrapped line's display width
    // should be near (terminalWidth - leading indent). After stripping the
    // 2-space indent, text area ≈ terminalWidth - 2. Lines wrap when they
    // fill ~50%+ of that area.
    let threshold = terminalWidth.map { max(($0 - 2) / 2, 40) } ?? 60

    var result: [String] = []
    var lastSource = -1   // input index of the line that started result.last
    var inCodeBlock = false

    for (i, line) in lines.enumerated() {
        // Track fenced code blocks
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") {
            inCodeBlock = !inCodeBlock
            result.append(line)
            lastSource = i
            continue
        }

        if inCodeBlock {
            result.append(line)
            lastSource = i
            continue
        }

        let shouldJoin = !result.isEmpty
            && !result.last!.isEmpty
            && !line.isEmpty
            && !noJoinOnto.contains(lastSource)
            && displayWidth(result.last!) >= threshold
            && !isStructuralLine(line)

        if shouldJoin {
            result[result.count - 1] += " " + line
        } else {
            result.append(line)
            lastSource = i
        }
    }

    return result.joined(separator: "\n")
}

/// Lines that represent structural elements and should never be joined.
func isStructuralLine(_ line: String) -> Bool {
    let t = line.trimmingCharacters(in: .whitespaces)
    if t.isEmpty { return false }
    if t.hasPrefix("#") { return true }
    if t.hasPrefix("- ") || t.hasPrefix("* ") || t.hasPrefix("+ ") { return true }
    if t.hasPrefix("• ") || t.hasPrefix("◦ ") { return true }
    if let c = t.first, "│┌├└╭╰".contains(c) { return true }
    if t.hasPrefix("> ") { return true }
    if t.hasPrefix("⏺") || t.hasPrefix("■") { return true }
    if t.hasPrefix("|") { return true }
    if t.hasPrefix("```") { return true }
    // Numbered list: "1. " or "1) "
    if let dot = t.firstIndex(of: "."), dot > t.startIndex,
       t[t.startIndex..<dot].allSatisfy({ $0.isNumber }),
       t.index(after: dot) < t.endIndex, t[t.index(after: dot)] == " " {
        return true
    }
    if let paren = t.firstIndex(of: ")"), paren > t.startIndex,
       t[t.startIndex..<paren].allSatisfy({ $0.isNumber }),
       t.index(after: paren) < t.endIndex, t[t.index(after: paren)] == " " {
        return true
    }
    return false
}

// MARK: - Path B: Leading 2-Space Pattern

/// 60%+ of non-empty lines have exactly 2 leading spaces (not 3+).
func hasLeadingTwoSpacePattern(_ lines: [String]) -> Bool {
    var twoSpaceCount = 0
    var nonEmptyCount = 0

    for line in lines {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { continue }
        nonEmptyCount += 1

        if line.hasPrefix("  ") && !line.hasPrefix("   ") {
            twoSpaceCount += 1
        }
    }

    guard twoSpaceCount >= 4 else { return false }
    return Double(twoSpaceCount) / Double(max(nonEmptyCount, 1)) >= 0.6
}
