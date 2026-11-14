#!/usr/bin/python3
import pathlib
import plistlib
import shlex
import subprocess
import uuid
import json
import sys

ROOT = pathlib.Path(__file__).resolve().parent
SERVICES = pathlib.Path.home() / 'Library/Services'

def write_plist(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(plistlib.dumps(value))

def set_dictionary_entry(domain, key, name, value):
    # defaults performs a per-entry merge, preserving unrelated shortcuts.
    xml = plistlib.dumps(value).decode()
    subprocess.run(['/usr/bin/defaults', 'write', domain, key, '-dict-add', json.dumps(name), xml], check=True)

clipboard_app = ROOT / 'build/ClipboardShelf.app'
clipboard_command = ('/usr/bin/open ' + shlex.quote(str(clipboard_app))) if clipboard_app.exists() else '/usr/bin/osascript ' + shlex.quote(str(ROOT / 'clipboard.applescript'))
# The native app owns Option-Command-C globally. The Service remains a launcher
# without a duplicate keyboard binding when the app is installed.
clipboard_key = '' if clipboard_app.exists() else '~@c'
entries = [
    ('Native Clipboard History', clipboard_key, clipboard_command),
    ('Native Screenshot OCR', '^~o', shlex.quote(str(ROOT / 'bin/screenshot-ocr'))),
    ('Native Save Screenshot', '~@s', shlex.quote(str(ROOT / 'bin/save-screenshot'))),
]
for name, key, command in entries:
    if '--clipboard-only' in sys.argv and name != 'Native Clipboard History':
        continue
    workflow = ROOT / 'workflows' / (name + '.workflow')
    service = {
        'NSMenuItem': {'default': name},
        'NSMessage': 'runWorkflowAsService',
        'NSRequiredContext': {},
        'NSSendTypes': [], 'NSReturnTypes': [],
        'NSKeyEquivalent': {'default': key},
    }
    write_plist(workflow / 'Contents/Info.plist', {'NSServices': [service]})
    action = {
        'ActionBundlePath': '/System/Library/Automator/Run Shell Script.action',
        'ActionName': 'Run Shell Script',
        'ActionParameters': {'COMMAND_STRING': command, 'inputMethod': 0, 'shell': '/bin/zsh', 'source': '', 'CheckedForUserDefaultShell': True},
        'AMAccepts': {'Container': 'List', 'Optional': True, 'Types': ['com.apple.cocoa.string']},
        'AMProvides': {'Container': 'List', 'Types': ['com.apple.cocoa.string']},
        'AMActionVersion': '2.0.3',
        'AMApplication': ['Automator'],
        'AMParameterProperties': {},
        'BundleIdentifier': 'com.apple.RunShellScript',
        'CFBundleVersion': '2.0.3',
        'Class Name': 'RunShellScriptAction',
        'InputUUID': str(uuid.uuid4()), 'OutputUUID': str(uuid.uuid4()), 'UUID': str(uuid.uuid4()),
        'isViewVisible': True,
    }
    write_plist(workflow / 'Contents/document.wflow', {
        'AMApplicationBuild': '523', 'AMApplicationVersion': '2.10', 'AMDocumentVersion': '2',
        'actions': [{'action': action, 'isViewVisible': True}],
        'connectors': [],
        'workflowMetaData': {
            'workflowTypeIdentifier': 'com.apple.Automator.servicesMenu',
            'serviceInputTypeIdentifier': 'com.apple.Automator.nothing',
            'serviceOutputTypeIdentifier': 'com.apple.Automator.nothing',
            'serviceProcessesInput': 0,
            'serviceApplicationBundleID': '', 'serviceApplicationPath': '',
            'serviceMenuTitle': name, 'serviceIsSticky': False,
        },
    })
    SERVICES.mkdir(parents=True, exist_ok=True)
    target = SERVICES / workflow.name
    if target.is_symlink() and target.resolve() == workflow:
        pass
    elif target.exists() or target.is_symlink():
        raise RuntimeError(f'Refusing to overwrite existing service: {target}')
    else:
        target.symlink_to(workflow, target_is_directory=True)
    set_dictionary_entry('pbs', 'NSServicesStatus', f'(null) - {name} - runWorkflowAsService', {
        'enabled_context_menu': True, 'enabled_services_menu': True, 'key_equivalent': key,
    })

# "Open as HTML" — right-click files in Finder to render in the browser.
html_workflow = ROOT / 'workflows' / 'Open as HTML.workflow'
html_command = shlex.quote(str(ROOT / 'bin/show-docs')) + ' "$@"'
html_service = {
    'NSMenuItem': {'default': 'Open as HTML'},
    'NSMessage': 'runWorkflowAsService',
    'NSRequiredContext': {},
    'NSSendTypes': ['com.apple.cocoa.fileURL'], 'NSReturnTypes': [],
    'NSKeyEquivalent': {'default': ''},
}
write_plist(html_workflow / 'Contents/Info.plist', {'NSServices': [html_service]})
html_action = {
    'ActionBundlePath': '/System/Library/Automator/Run Shell Script.action',
    'ActionName': 'Run Shell Script',
    'ActionParameters': {'COMMAND_STRING': html_command, 'inputMethod': 1, 'shell': '/bin/zsh', 'source': '', 'CheckedForUserDefaultShell': True},
    'AMAccepts': {'Container': 'List', 'Optional': False, 'Types': ['com.apple.cocoa.fileURL']},
    'AMProvides': {'Container': 'List', 'Types': ['com.apple.cocoa.string']},
    'AMActionVersion': '2.0.3',
    'AMApplication': ['Automator'],
    'AMParameterProperties': {},
    'BundleIdentifier': 'com.apple.RunShellScript',
    'CFBundleVersion': '2.0.3',
    'Class Name': 'RunShellScriptAction',
    'InputUUID': str(uuid.uuid4()), 'OutputUUID': str(uuid.uuid4()), 'UUID': str(uuid.uuid4()),
    'isViewVisible': True,
}
write_plist(html_workflow / 'Contents/document.wflow', {
    'AMApplicationBuild': '523', 'AMApplicationVersion': '2.10', 'AMDocumentVersion': '2',
    'actions': [{'action': html_action, 'isViewVisible': True}],
    'connectors': [],
    'workflowMetaData': {
        'workflowTypeIdentifier': 'com.apple.Automator.servicesMenu',
        'serviceInputTypeIdentifier': 'com.apple.Automator.fileSystemObject',
        'serviceOutputTypeIdentifier': 'com.apple.Automator.nothing',
        'serviceProcessesInput': 1,
        'serviceApplicationBundleID': '', 'serviceApplicationPath': '',
        'serviceMenuTitle': 'Open as HTML', 'serviceIsSticky': False,
    },
})
html_target = SERVICES / html_workflow.name
if html_target.is_symlink() and html_target.resolve() == html_workflow:
    pass
elif html_target.exists() or html_target.is_symlink():
    raise RuntimeError(f'Refusing to overwrite existing service: {html_target}')
else:
    html_target.symlink_to(html_workflow, target_is_directory=True)
set_dictionary_entry('pbs', 'NSServicesStatus', '(null) - Open as HTML - runWorkflowAsService', {
    'enabled_context_menu': True, 'enabled_services_menu': True, 'key_equivalent': '',
})

if '--clipboard-only' in sys.argv:
    subprocess.run(['/System/Library/CoreServices/pbs', '-update'], check=True)
    print('Clipboard Service opens ClipboardShelf; the running app owns Option-Command-C.')
    sys.exit(0)

# macOS symbolic shortcut 31: copy selected area to clipboard.
set_dictionary_entry('com.apple.symbolichotkeys', 'AppleSymbolicHotKeys', '31', {
    'enabled': True,
    'value': {'type': 'standard', 'parameters': [115, 1, 786432]},
})
# The naming workflow owns Option-Command-S; avoid a duplicate native binding.
screenshots = pathlib.Path.home() / 'Screenshots'
screenshots.mkdir(exist_ok=True)
subprocess.run(['/usr/bin/defaults', 'write', 'com.apple.screencapture', 'location', '-string', str(screenshots)], check=True)
set_dictionary_entry('com.apple.symbolichotkeys', 'AppleSymbolicHotKeys', '30', {
    'enabled': False,
    'value': {'type': 'standard', 'parameters': [115, 1, 1572864]},
})
subprocess.run(['/System/Library/CoreServices/pbs', '-update'], check=True)
subprocess.run(['/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings', '-u'], check=True)
print('Installed Control-Option-S, Option-Command-C, Control-Option-O, Option-Command-S, and Open as HTML.')
