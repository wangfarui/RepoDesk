import AppKit
import Foundation

@main
struct GitDiffSelectionVerification {
    @MainActor
    static func main() {
        let rows = [
            GitDiffSelectableTextRow(text: "let first = 1", selectedLine: 1),
            GitDiffSelectableTextRow(text: "", height: 25, gapID: "gap-1"),
            GitDiffSelectableTextRow(text: "let third = 3", selectedLine: 3)
        ]
        let model = GitDiffSelectableTextModel(rows: rows)
        let fullRange = NSRange(
            location: 0,
            length: (model.storageText as NSString).length
        )

        require(
            model.copiedText(in: fullRange) == "let first = 1\n\nlet third = 3",
            "Diff copy text included a non-code placeholder or lost line breaks."
        )
        let sourceMarkerModel = GitDiffSelectableTextModel(rows: [
            GitDiffSelectableTextRow(
                text: "before\(GitDiffSelectableTextModel.emptyLineMarker)after"
            )
        ])
        require(
            sourceMarkerModel.copiedText(in: NSRange(
                location: 0,
                length: (sourceMarkerModel.storageText as NSString).length
            )) == "before\(GitDiffSelectableTextModel.emptyLineMarker)after",
            "Diff copy removed a zero-width character that belonged to source code."
        )
        require(
            model.row(atVerticalOffset: 30)?.gapID == "gap-1",
            "Collapsed gap hit testing did not preserve its action row."
        )

        let query = "queryInventoryGoodsPurchaseCost"
        let searchModel = GitDiffSelectableTextModel(rows: [
            GitDiffSelectableTextRow(text: "before"),
            GitDiffSelectableTextRow(text: ""),
            GitDiffSelectableTextRow(text: "public func \(query)()")
        ])
        let searchMatch = searchModel.searchMatches(
            query: query,
            options: ContentSearchOptions()
        ).first
        require(
            searchMatch.map {
                (searchModel.storageText as NSString).substring(with: $0.range)
            } == query,
            "Diff search range drifted after an empty selectable row."
        )

        verifySearchSelectionAcrossExpandedContext()

        let textView = GitDiffSelectableTextViewSurface(frame: NSRect(
            x: 0,
            y: 0,
            width: 400,
            height: 69
        ))
        textView.configure()
        textView.apply(model)
        require(textView.isSelectable, "Diff text must remain selectable.")
        require(!textView.isEditable, "Diff text must remain read-only.")
        require(
            textView.string == model.storageText,
            "The native selection surface did not load all code rows."
        )

        print("Git diff multi-line selection verification passed")
    }

    private static func verifySearchSelectionAcrossExpandedContext() {
        let model = GitDiffSelectableTextModel(rows: [
            GitDiffSelectableTextRow(text: "猫"),
            GitDiffSelectableTextRow(text: "", gapID: "context"),
            GitDiffSelectableTextRow(text: "😀 猫"),
            GitDiffSelectableTextRow(text: ""),
            GitDiffSelectableTextRow(text: "end")
        ])
        let document = GitDiffSearchDocument(lines: ["猫", "hidden 猫", "more", "😀 猫", "", "end"])
        let selection = (model.storageText as NSString).range(of: "猫", options: .backwards)
        let projected = document.projectedSelection(selection, from: model, gapLineCounts: ["context": 2])
        let expected = (document.text as NSString).range(of: "猫", options: .backwards)
        require(projected == expected, "Expanding folded context drifted from the selected occurrence.")

        let multilineSelection = NSRange(
            location: selection.location,
            length: (model.storageText as NSString).length - selection.location
        )
        let multilineRange = document.projectedSelection(
            multilineSelection, from: model, gapLineCounts: ["context": 2]
        )
        var state = ContentFindState()
        state.present(selection: multilineRange, in: document.text)
        require(state.query == "猫\n\nend", "Selected text included a display-only empty line marker.")
        require(state.documentMatchRanges(in: document.text) == [multilineRange].compactMap { $0 },
                "Search lost a multiline occurrence.")
        if let multilineRange {
            let firstLine = document.lineIndex(at: multilineRange.location)
            let highlights = document.highlights(for: multilineRange, startingAt: firstLine)
            require(highlights.map(\.line) == [3, 5], "Highlighting did not follow the matching lines.")
            require(highlights.map(\.range) == [NSRange(location: 3, length: 1), NSRange(location: 0, length: 3)],
                    "Highlighted columns drifted around Unicode or blank lines.")
        }

        let collapsedSelection = NSRange(location: 0, length: (model.storageText as NSString).length)
        require(
            document.projectedSelection(collapsedSelection, from: model, gapLineCounts: ["context": 2]) == nil,
            "A selection crossing a collapsed gap picked text the user had not selected."
        )
    }

    private static func require(
        _ condition: @autoclosure () -> Bool,
        _ message: String
    ) {
        guard condition() else {
            fputs("Verification failed: \(message)\n", stderr)
            exit(1)
        }
    }
}
