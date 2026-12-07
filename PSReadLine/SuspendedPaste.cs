// SPDX-License-Identifier: MIT
using System;
using System.Collections.Generic;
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
        // A block may already have performed side effects. Never replay it
        // as though it were known unexecuted queued input.
        internal bool ReviewOnly { get; }
        internal bool CanResume => !ReviewOnly && StatementCount.HasValue;
        private bool _counted;
        private int? _statementCount;
        // The reader thread captures text only. Parse on the foreground
        // editor thread when displaying or reviewing a suspended paste.
        internal int? StatementCount
        {
            get
            {
                if (!_counted)
                {
                    _statementCount = GetTopLevelStatements(Text)?.Count;
                    _counted = true;
                }
                return _statementCount;
            }
        }

        internal SuspendedPaste(string text, bool reviewOnly = false)
        {
            Text = text;
            ReviewOnly = reviewOnly;
            int lines = 0;
            foreach (char c in text)
                if (c == '\n') lines++;
            LineCount = lines + (text.Length != 0 && text[text.Length - 1] != '\n' ? 1 : 0);

        }

        private static IReadOnlyList<StatementAst> GetTopLevelStatements(string text)
        {
            var ast = Parser.ParseInput(text, out _, out var errors);
            // A named block, script-wide requirement, param block or trap can
            // change the semantics of the entire script. Do not split based
            // on statement extents for those cases.
            if (errors.Length != 0 || ast.ParamBlock != null || ast.BeginBlock != null ||
                ast.ProcessBlock != null || ast.DynamicParamBlock != null || ast.CleanBlock != null ||
                ast.ScriptRequirements != null || ast.UsingStatements.Count != 0 ||
                ast.EndBlock == null || !ast.EndBlock.Unnamed || ast.EndBlock.Traps?.Count > 0)
                return null;
            return ast.EndBlock.Statements;
        }

        // Only when we own the complete clipboard (or captured remainder)
        // and start with an empty buffer can AST extents supply reliable
        // lookahead. A newline strictly inside a top-level statement belongs
        // to that statement, even if the prefix alone happens to parse.
        // No source rewriting, and no new final submission is invented.
        internal static IEnumerable<PSKeyInfo> PlanLines(string text, bool bypassErrors, bool useAst)
        {
            var statements = useAst && text.Length <= Capture.MaxChars
                ? GetTopLevelStatements(text) : null;
            int start = 0;
            int statement = 0;
            for (int i = 0; i < text.Length; i++)
            {
                if (text[i] != '\n') continue;
                if (statements != null)
                {
                    while (statement < statements.Count &&
                        statements[statement].Extent.EndOffset <= i)
                        statement++;
                    if (statement < statements.Count &&
                        statements[statement].Extent.StartOffset < i &&
                        i < statements[statement].Extent.EndOffset)
                        continue;
                }
                yield return PSKeyInfo.PasteLine(text.Substring(start, i - start), submit: true,
                    bypassErrors: bypassErrors);
                start = i + 1;
            }
            if (start < text.Length)
                yield return PSKeyInfo.PasteLine(text.Substring(start), submit: false,
                    bypassErrors: bypassErrors);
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
