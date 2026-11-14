try
    -- Let the Option-Command trigger keys be released before sending keys.
    delay 0.05
    tell application "System Events"
        key code 49 using command down
        delay 0.01
        key code 21 using command down
    end tell
on error errorText number errorNumber
    display dialog "Allow the requesting workflow under System Settings → Privacy & Security → Accessibility, then try Option-Command-C again. If macOS asks to control System Events, allow that too." with title "Clipboard History permission" buttons {"OK"} default button "OK"
end try
