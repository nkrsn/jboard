import UIKit

final class ProxyDocument: TextDocument {
    private let proxy: () -> UITextDocumentProxy
    init(proxy: @escaping () -> UITextDocumentProxy) { self.proxy = proxy }
    var beforeInput: String? {
        let p = proxy()
        if let before = p.documentContextBeforeInput { return before }
        if !p.hasText || p.documentContextAfterInput != nil { return "" }
        return nil
    }
    var afterInput: String? { proxy().documentContextAfterInput }
    var selection: String? { proxy().selectedText }
    func insertText(_ text: String) { proxy().insertText(text) }
    func moveCursor(byUTF16Offset offset: Int) { proxy().adjustTextPosition(byCharacterOffset: offset) }
    func deleteBackward() { proxy().deleteBackward() }
}
