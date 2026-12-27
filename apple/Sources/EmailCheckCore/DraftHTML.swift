import Foundation

// Load only this document in the composer. Pass the draft as data to the
// isolated WebKit content world, never as part of the script or document.
enum DraftHTML {
    static let document = """
        <!doctype html><html><head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <style>
          :root { color-scheme: light dark; font: -apple-system-body; }
          body { margin: 0; overflow-wrap: anywhere; }
          #message { min-height: calc(100vh - 12px); outline: none; padding: 6px 0; }
          #message:empty::before {
            content: attr(aria-placeholder); position: absolute; opacity: .58; pointer-events: none;
          }
          p,pre { margin: 0 0 .6em; }
          img,table { max-width: 100%; height: auto; }
          pre { white-space: pre-wrap; }
          blockquote { margin: .5em 0; padding-left: 1em; border-left: 3px solid GrayText; }
        </style></head>
        <body><div id="message" role="textbox" aria-label="Message" aria-multiline="true"
          aria-placeholder="Write your message" contenteditable="true" spellcheck="true"></div></body></html>
        """

    static let install = #"""
        const editor = document.getElementById('message');
        if (html) editor.innerHTML = html;
        else if (text) editor.innerText = text;
        document.execCommand('defaultParagraphSeparator', false, 'p');
        document.execCommand('styleWithCSS', false, false);
        let selection, changed = false;
        const notify = data => window.webkit.messageHandlers.draft.postMessage(data);
        const content = () => {
          if (!changed) return null;
          // WebKit emits <strike>. The shared composer sanitizer uses <s>.
          const result = editor.innerHTML.replace(/<(\/?)strike>/gi, '<$1s>');
          return { html: result, text: editor.innerText };
        };
        const update = () => {
          changed = true;
          notify(content());
        };
        editor.addEventListener('input', update);
        // Pasted pages can include scripts, styles and links to local files.
        editor.addEventListener('paste', event => {
          event.preventDefault();
          const text = event.clipboardData.getData('text/plain');
          if (text) document.execCommand('insertText', false, text);
        });
        editor.addEventListener('drop', event => event.preventDefault());
        document.addEventListener('selectionchange', () => {
          const current = getSelection();
          if (!current.rangeCount || !editor.contains(current.anchorNode)) return;
          selection = current.getRangeAt(0).cloneRange();
          const active = ['bold','italic','underline','strikeThrough','insertOrderedList','insertUnorderedList']
            .filter(command => document.queryCommandState(command));
          notify({active});
        });
        const focus = () => {
          editor.focus();
          const current = getSelection();
          if (selection && editor.contains(selection.commonAncestorContainer)) {
            current.removeAllRanges();
            current.addRange(selection);
          } else {
            current.collapse(editor, 0);
          }
        };
        window.draft = {
          content, focus,
          format(command, value) {
            focus();
            const before = editor.innerHTML;
            if (command === 'createLink' && getSelection().isCollapsed) {
              const link = document.createElement('a');
              link.href = value;
              link.textContent = value;
              document.execCommand('insertHTML', false, link.outerHTML);
            } else {
              document.execCommand(command, false, value);
            }
            if (before !== editor.innerHTML) update();
          }
        };
        """#
}
