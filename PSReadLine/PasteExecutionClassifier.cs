using System;
using System.Collections.Generic;
using System.Management.Automation;
using System.Management.Automation.Language;
using System.Management.Automation.Runspaces;
using Microsoft.PowerShell.Commands;

namespace Microsoft.PowerShell
{
    // Public so the same classifier can be exercised in an isolated runspace
    // without constructing a PSConsoleReadLine editor or injecting keystrokes.
    public static class PasteExecutionClassifier
    {
        public enum Decision
        {
            ContinueSuccess,
            ContinueUnknownStatus,
            ContinueExplicitErrorAction,
            StopParseError,
            StopInterrupted,
            StopPipelineFailure,
            StopUnclassifiedFailure
        }

        private enum ExplicitAction { None, SilentlyContinue, Ignore, Continue }

        private static bool Eq(string a, string b) =>
            string.Equals(a, b, StringComparison.OrdinalIgnoreCase);

        private static object Unwrap(object item) =>
            item is PSObject wrapped ? wrapped.BaseObject : item;

        private static bool IsLiteralArgument(CommandElementAst element)
        {
            if (element is ConstantExpressionAst)
                return true;
            if (element is ArrayLiteralAst array)
            {
                foreach (var child in array.Elements)
                    if (!IsLiteralArgument(child)) return false;
                return true;
            }
            if (element is CommandParameterAst parameter)
                return parameter.Argument == null || IsLiteralArgument(parameter.Argument);
            // No splatting, substitutions, script blocks, invocations or evaluation.
            // A plain variable reference is safe to inspect, but its value is not
            // evaluated by this classifier. ErrorAction itself must be literal.
            return element is VariableExpressionAst variable && !variable.Splatted;
        }

        private static ExplicitAction GetAction(ScriptBlockAst ast, out string name)
        {
            name = null;
            if (ast.ParamBlock != null || ast.BeginBlock != null || ast.ProcessBlock != null ||
                ast.DynamicParamBlock != null || ast.EndBlock == null ||
                ast.EndBlock.Traps?.Count > 0 || ast.EndBlock.Statements.Count != 1 ||
                !(ast.EndBlock.Statements[0] is PipelineAst pipeline) ||
                pipeline.PipelineElements.Count != 1 ||
                !(pipeline.PipelineElements[0] is CommandAst command) ||
                command.InvocationOperator != TokenKind.Unknown || command.Redirections.Count != 0)
                return ExplicitAction.None;

            name = command.GetCommandName();
            if (string.IsNullOrEmpty(name)) return ExplicitAction.None;
            // No paths, wildcard command resolution, or dynamic invocation.
            foreach (char c in name)
                if (!char.IsLetterOrDigit(c) && c != '-' && c != '_' && c != '.' && c != '\\')
                    return ExplicitAction.None;
            if (name.IndexOf('-') < 0) return ExplicitAction.None;

            ExplicitAction result = ExplicitAction.None;
            bool found = false;
            for (int i = 1; i < command.CommandElements.Count; i++)
            {
                var element = command.CommandElements[i];
                if (!IsLiteralArgument(element)) return ExplicitAction.None;
                if (!(element is CommandParameterAst p)) continue;
                if (!Eq(p.ParameterName, "ErrorAction") && !Eq(p.ParameterName, "ea"))
                {
                    // Ambiguous abbreviated ErrorAction may conflict with the full name.
                    if ("ErrorAction".StartsWith(p.ParameterName, StringComparison.OrdinalIgnoreCase))
                        return ExplicitAction.None;
                    continue;
                }
                if (found) return ExplicitAction.None;
                found = true;
                var argument = p.Argument;
                if (argument == null && i + 1 < command.CommandElements.Count)
                    argument = command.CommandElements[++i] as ExpressionAst;
                if (!(argument is StringConstantExpressionAst literal)) return ExplicitAction.None;
                if (Eq(literal.Value, "SilentlyContinue")) result = ExplicitAction.SilentlyContinue;
                else if (Eq(literal.Value, "Ignore")) result = ExplicitAction.Ignore;
                else if (Eq(literal.Value, "Continue")) result = ExplicitAction.Continue;
                else return ExplicitAction.None;
            }
            return result;
        }

        // Called before submission only when Ignore needs actual command resolution.
        // The caller uses Get-Command -ListImported, never module auto-loading.
        public static string GetIgnoreCandidate(string command)
        {
            var ast = Parser.ParseInput(command ?? "", out _, out var errors);
            return errors.Length == 0 && GetAction(ast, out var name) == ExplicitAction.Ignore
                ? name : null;
        }

        private static bool MatchesCmdlet(string name, CommandInfo info)
        {
            if (!(info is CmdletInfo)) return false;
            int slash = name.LastIndexOf('\\');
            if (slash < 0) return Eq(name, info.Name);
            return Eq(name.Substring(0, slash), info.ModuleName) &&
                Eq(name.Substring(slash + 1), info.Name);
        }

        private static bool LooksLikeExplicitNonTerminatingError(ErrorRecord error, long historyId, string name)
        {
            var invocation = error.InvocationInfo;
            if (invocation == null || invocation.HistoryId != historyId ||
                !MatchesCmdlet(name, invocation.MyCommand)) return false;

            // PowerShell's MshCommandRuntime.ThrowTerminatingError populates the
            // exception stack if it is empty. A fresh unthrown exception from
            // WriteError, as used by Get-Process for a missing process, does not
            // have that stack. This is intentionally a conservative heuristic,
            // not a public engine guarantee that every WriteError is identifiable.
            var exception = error.Exception;
            if (exception == null || exception is RuntimeException ||
                exception is OperationCanceledException || exception is AggregateException ||
                exception is System.Reflection.TargetInvocationException ||
                !string.IsNullOrEmpty(exception.StackTrace)) return false;

            switch (error.CategoryInfo.Category)
            {
                case ErrorCategory.ParserError:
                case ErrorCategory.SyntaxError:
                case ErrorCategory.MetadataError:
                case ErrorCategory.OperationStopped:
                case ErrorCategory.InvalidArgument:
                case ErrorCategory.InvalidType:
                case ErrorCategory.SecurityError:
                    return false;
                default:
                    return true;
            }
        }

        public static bool ShouldDiscard(Decision decision) =>
            decision != Decision.ContinueSuccess && decision != Decision.ContinueUnknownStatus &&
            decision != Decision.ContinueExplicitErrorAction;

        public static Decision Classify(string command, long previousHistoryId, bool? lastRunStatus,
            HistoryInfo history, object[] before, object[] after, CommandInfo resolvedIgnoreCmdlet = null)
        {
            var ast = Parser.ParseInput(command ?? "", out _, out var parseErrors);
            if (parseErrors.Length != 0) return Decision.StopParseError;

            // The latest history item must be the submitted command, not a stale
            // entry (even if the user repeated exactly the same command).
            bool fresh = history != null && history.Id > previousHistoryId &&
                previousHistoryId >= 0 && string.Equals(history.CommandLine, command, StringComparison.Ordinal);
            if (fresh)
            {
                if (history.ExecutionStatus == PipelineState.Stopped ||
                    history.ExecutionStatus == PipelineState.Stopping)
                    return Decision.StopInterrupted;
                if (history.ExecutionStatus == PipelineState.Failed)
                    return Decision.StopPipelineFailure;
            }

            // As before, successful or unknown status does not imply failure.
            // A positively identified parse or pipeline failure above wins.
            if (lastRunStatus == true) return Decision.ContinueSuccess;
            if (!lastRunStatus.HasValue) return Decision.ContinueUnknownStatus;
            if (!fresh || history.ExecutionStatus != PipelineState.Completed || before == null || after == null)
                return Decision.StopUnclassifiedFailure;

            var action = GetAction(ast, out string name);
            if (action == ExplicitAction.None) return Decision.StopUnclassifiedFailure;

            // Compare ErrorRecord references, not error counts or message text.
            // $Error is bounded and repeated failures can have identical text.
            var old = new HashSet<object>(ReferenceEqualityComparer.Instance);
            foreach (object item in before) old.Add(Unwrap(item));
            int newCount = 0;
            bool sawOld = false;
            foreach (object item in after)
            {
                object value = Unwrap(item);
                if (old.Contains(value)) { sawOld = true; continue; }
                newCount++;
                if (!(value is ErrorRecord record) ||
                    !LooksLikeExplicitNonTerminatingError(record, history.Id, name))
                    return Decision.StopUnclassifiedFailure;
            }

            // If the old error list vanished entirely, we cannot prove what
            // happened. This also catches most $Error.Clear()/rollover cases.
            if (before.Length > 0 && !sawOld) return Decision.StopUnclassifiedFailure;

            if (action == ExplicitAction.Ignore)
            {
                // Ignore doesn't append to $Error. Require a previously resolved
                // imported binary cmdlet, a completed matching history entry,
                // and no new records. Never infer this from a native argument.
                return newCount == 0 && MatchesCmdlet(name, resolvedIgnoreCmdlet)
                    ? Decision.ContinueExplicitErrorAction : Decision.StopUnclassifiedFailure;
            }
            return newCount > 0 ? Decision.ContinueExplicitErrorAction : Decision.StopUnclassifiedFailure;
        }
    }
}
