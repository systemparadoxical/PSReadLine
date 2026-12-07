// SPDX-License-Identifier: MIT
using System;
using System.Management.Automation.Language;
using System.Text;

namespace Microsoft.PowerShell
{
    // Process-local and intentionally never serialized to history or logs.
    // A terminal paste is unframed, so this is a best-effort literal capture,
    // not a guarantee of the original clipboard contents.
    internal sealed class SuspendedPaste
    {
        internal string Text { get; }
        internal int LineCount { get; }
        internal int? StatementCount { get; }

        internal SuspendedPaste(string text)
        {
            Text = text;
            int lines = 0;
            foreach (char c in text)
                if (c == '\n') lines++;
            LineCount = lines + (text.Length != 0 && text[text.Length - 1] != '\n' ? 1 : 0);

            var ast = Parser.ParseInput(text, out _, out var errors);
            // Top-level statements are not the same as pipelines or executed
            // commands in nested blocks. Do not invent a count on invalid input.
            if (errors.Length == 0 && ast.ParamBlock == null && ast.BeginBlock == null &&
                ast.ProcessBlock == null && ast.DynamicParamBlock == null && ast.EndBlock != null &&
                ast.EndBlock.Unnamed)
                StatementCount = ast.EndBlock.Statements.Count;
        }

        internal sealed class Capture
        {
            internal const int MaxChars = 1024 * 1024;
            private readonly StringBuilder _text = new StringBuilder();
            private bool _invalid;

            internal void Add(PSKeyInfo key)
            {
                if (_invalid) return;
                if (key.PasteText != null)
                {
                    if (key.PasteText.Length > MaxChars - _text.Length - (key.PasteSubmit ? 1 : 0))
                    {
                        Invalidate();
                        return;
                    }
                    _text.Append(key.PasteText);
                    if (key.PasteSubmit) _text.Append('\n');
                    return;
                }
                char c = key.KeyChar;
                if (key.Control || key.Alt || (char.IsControl(c) && c != '\n' && c != '\t') ||
                    _text.Length >= MaxChars)
                {
                    Invalidate();
                    return;
                }
                _text.Append(c);
            }

            private void Invalidate()
            {
                _invalid = true;
                _text.Clear();
            }

            internal SuspendedPaste Finish() =>
                !_invalid && _text.Length > 0 ? new SuspendedPaste(_text.ToString()) : null;
        }
    }
}
