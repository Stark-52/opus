import AppKit
import SwiftTerm

final class OpusTerminalView: TerminalView {
    weak var owner: TerminalContainerView?

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        owner?.syncAttachmentFocus()
    }

    override func paste(_ sender: Any) {
        if let owner {
            owner.window?.makeFirstResponder(self)
            owner.syncAttachmentFocus()
            owner.pasteFromPasteboard()
        } else {
            super.paste(sender)
        }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)),
           NSPasteboard.general.availableType(from: AttachmentInput.mediaTypes) != nil { return true }
        return super.validateUserInterfaceItem(item)
    }
}
