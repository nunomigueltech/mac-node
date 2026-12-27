import AppKit

// The Spelling panel's language menu. AppKit's action for it, `_changeLanguage:`, also saves the choice as the
// spelling language of every app; `setLanguage(_:)` changes it for this process alone and saves nothing.

private let changeLanguageAction = "_changeLanguage:"

@MainActor
func keepSpellingLanguageInTheCopy() {
    let block: @convention(block) (NSSpellChecker, NSPopUpButton?) -> Void = { checker, popUp in
        MainActor.assumeIsolated {
            guard let language = popUp?.selectedItem.flatMap(spellingLanguage(of:)) else {
                return say("BLOCKED \(changeLanguageAction)")
            }
            if !checker.setLanguage(language) {
                unreportedFailures.append("The spelling language could not be set to \(language.debugDescription)")
            }
        }
    }
    // The action left in place would change the setting of every app, so a copy without this does not run.
    if !replaceAndProve(NSSpellChecker.self, changeLanguageAction, block) {
        say("FATAL the spelling language menu is not replaced")
        _exit(94)
    }
}

// Ignoring a word. AppKit tells the spell server through the method that also learns words, which is blocked, so the
// word is put on the document's ignored list in this process instead, which is what the app reads.

@MainActor
func keepIgnoredWordsInTheCopy() {
    let block: @convention(block) (NSSpellChecker, NSString, Int) -> Void = { checker, word, tag in
        MainActor.assumeIsolated {
            let ignored = checker.ignoredWords(inSpellDocumentWithTag: tag) ?? []
            checker.setIgnoredWords(ignored + [word as String], inSpellDocumentWithTag: tag)
        }
    }
    replace(NSSpellChecker.self, "ignoreWord:inSpellDocumentWithTag:", block)
}

/// The language that an item of the panel's menu stands for: the menu holds each with its speller, as
/// `[language, vendor]`.
private func spellingLanguage(of item: NSMenuItem) -> String? {
    (item.representedObject as? [String])?.first
}

/// Whether the item is one of the panel's menu that names no language, such as "Automatic by Language" or the way to
/// the system's settings: what those change is not the copy's alone.
func choosesNoSpellingLanguage(_ item: NSMenuItem) -> Bool {
    guard let popUp = item.target as? NSPopUpButtonCell,
        popUp.action.map(NSStringFromSelector) == changeLanguageAction
    else { return false }
    return spellingLanguage(of: item) == nil
}
