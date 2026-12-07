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
            StopUnclassifiedFailure,
            ContinueNativeExit,
            ContinueNoOperation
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

        private static PipelineAst GetSinglePipeline(ScriptBlockAst ast)
        {
            if (ast.ParamBlock != null || ast.BeginBlock != null || ast.ProcessBlock != null ||
                ast.DynamicParamBlock != null || ast.EndBlock == null ||
                ast.EndBlock.Traps?.Count > 0 || ast.EndBlock.Statements.Count != 1)
                return null;
            return ast.EndBlock.Statements[0] as PipelineAst;
        }

        private static ExplicitAction GetAction(CommandAst command, out string name)
        {
            name = null;
            if (command == null || command.InvocationOperator != TokenKind.Unknown ||
                command.Redirections.Count != 0)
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
            var pipeline = GetSinglePipeline(ast);
            return errors.Length == 0 && pipeline?.PipelineElements.Count == 1 &&
                GetAction(pipeline.PipelineElements[0] as CommandAst, out var name) == ExplicitAction.Ignore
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

        // A console host may omit the history ID on an ErrorRecord. In that
        // case require the actual invocation line to match the submitted command.
        // Never match a different, positively identified history entry.
        private static bool MatchesName(string name, CommandInfo info)
        {
            if (string.IsNullOrEmpty(name) || info == null) return false;
            int slash = name.LastIndexOf('\\');
            return slash < 0 ? Eq(name, info.Name)
                : Eq(name.Substring(0, slash), info.ModuleName) && Eq(name.Substring(slash + 1), info.Name);
        }

        private static bool MatchesInvocation(InvocationInfo invocation, long historyId, string command, CommandAst stage)
        {
            if (invocation == null || invocation.MyCommand == null) return false;
            if (invocation.HistoryId > 0 ? invocation.HistoryId != historyId
                : !SameCommand(invocation.Line, command) && !SameCommand(invocation.Line, stage.Extent.Text))
                return false;
            return (invocation.MyCommand is CmdletInfo || invocation.MyCommand is FunctionInfo) &&
                MatchesName(stage.GetCommandName(), invocation.MyCommand);
        }

        // Attribute each fresh error to exactly one stage. An explicitly
        // suppressed upstream error must not excuse an unrelated downstream error.
        // Repeated invocations of the same command name are intentionally ambiguous.
        private static bool IsExpectedPipelineError(ErrorRecord error, long historyId, string text, PipelineAst pipeline)
        {
            if (pipeline == null || error.InvocationInfo?.MyCommand == null) return false;
            CommandAst match = null;
            foreach (var element in pipeline.PipelineElements)
            {
                if (!(element is CommandAst stage) || stage.InvocationOperator != TokenKind.Unknown ||
                    string.IsNullOrEmpty(stage.GetCommandName()) || stage.Redirections.Count != 0)
                    return false;
                foreach (var argument in stage.CommandElements)
                    if (!IsLiteralArgument(argument)) return false;
                if (!MatchesName(stage.GetCommandName(), error.InvocationInfo.MyCommand)) continue;
                if (match != null) return false;
                match = stage;
            }
            if (match == null) return false;
            var action = GetAction(match, out _);
            return (action == ExplicitAction.SilentlyContinue || action == ExplicitAction.Continue) &&
                LooksLikeExplicitNonTerminatingError(error, historyId, text, match);
        }

        // Ignore trailing whitespace only for correlation with engine history,
        // never for the command returned to the host or stored by the editor.
        private static bool SameCommand(string a, string b) =>
            a != null && b != null && string.Equals(a.TrimEnd(), b.TrimEnd(), StringComparison.Ordinal);

        private static bool LooksLikeExplicitNonTerminatingError(ErrorRecord error, long historyId, string command, CommandAst stage)
        {
            if (!MatchesInvocation(error.InvocationInfo, historyId, command, stage)) return false;

            var exception = error.Exception;
            if (exception == null || exception is ParameterBindingException ||
                exception is CommandNotFoundException || exception is ActionPreferenceStopException ||
                exception is PipelineStoppedException || exception is OperationCanceledException ||
                exception is AggregateException || exception is System.Reflection.TargetInvocationException)
                return false;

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
                case ErrorCategory.ObjectNotFound:
                    // Provider commands can catch a thrown lookup exception and
                    // report it as nonterminating (Get-PSDrive is an example).
                    // CDXML commands can also report object-not-found records.
                    // A stack trace or RuntimeException alone is not proof of
                    // termination. Require the matching completed pipeline and
                    // explicit action in Classify, and reject bare script throws.
                    return !(exception is RuntimeException) ||
                        exception is DriveNotFoundException || exception is ItemNotFoundException ||
                        exception is ProviderNotFoundException ||
                        exception.GetType().FullName == "Microsoft.PowerShell.Cmdletization.Cim.CimJobException";
                default:
                    // Retain the stricter heuristic for other error categories.
                    return !(exception is RuntimeException) && string.IsNullOrEmpty(exception.StackTrace);
            }
        }

        // Resolve only one static command, never evaluate its arguments.
        // This is a candidate, NOT evidence that the command is native.
        public static string GetNativeCandidate(string text)
        {
            var ast = Parser.ParseInput(text ?? "", out _, out var errors);
            if (errors.Length != 0 || ast.ParamBlock != null || ast.BeginBlock != null ||
                ast.ProcessBlock != null || ast.DynamicParamBlock != null ||
                ast.EndBlock == null || ast.EndBlock.Traps?.Count > 0 ||
                ast.EndBlock.Statements.Count != 1 ||
                !(ast.EndBlock.Statements[0] is PipelineAst pipeline) ||
                pipeline.PipelineElements.Count != 1 ||
                !(pipeline.PipelineElements[0] is CommandAst command) ||
                command.InvocationOperator != TokenKind.Unknown)
                return null;
            // A literal stderr discard does not change which native command
            // ran. Do not allow arbitrary file paths, expressions or merging.
            foreach (var redirection in command.Redirections)
            {
                if (!(redirection is FileRedirectionAst file) ||
                    file.FromStream != RedirectionStream.Error ||
                    !(file.Location is VariableExpressionAst target) || target.Splatted ||
                    !Eq(target.VariablePath.UserPath, "null"))
                    return null;
            }
            var name = command.GetCommandName();
            if (string.IsNullOrEmpty(name)) return null;
            foreach (char ch in name)
                if (!char.IsLetterOrDigit(ch) && ch != '-' && ch != '_' && ch != '.' &&
                    ch != '\\' && ch != '/' && ch != ':') return null;
            for (int i = 1; i < command.CommandElements.Count; i++)
                if (!IsLiteralArgument(command.CommandElements[i])) return null;
            return name;
        }

        public static bool IsFreshHistory(string command, long previousHistoryId, HistoryInfo history) =>
            history != null && history.Id > previousHistoryId && previousHistoryId >= 0 &&
            SameCommand(history.CommandLine, command);

        public static bool ShouldDiscard(Decision decision) =>
            decision != Decision.ContinueSuccess && decision != Decision.ContinueUnknownStatus &&
            decision != Decision.ContinueExplicitErrorAction && decision != Decision.ContinueNativeExit &&
            decision != Decision.ContinueNoOperation;

        // A comment-only submission can inherit $? from the preceding command
        // in ConsoleHost. It is not evidence of a second failure. Only ordinary
        // comments and whitespace qualify; leave #requires to the engine.
        internal static bool IsNoOperation(Token[] tokens)
        {
            foreach (var token in tokens)
            {
                if (token.Kind == TokenKind.Comment)
                {
                    if (token.Text.TrimStart().StartsWith("#requires", StringComparison.OrdinalIgnoreCase))
                        return false;
                    continue;
                }
                if (token.Kind != TokenKind.NewLine && token.Kind != TokenKind.EndOfInput)
                    return false;
            }
            return true;
        }

        private static bool HasUnchangedErrors(object[] before, object[] after)
        {
            if (before == null || after == null || before.Length != after.Length) return false;
            for (int i = 0; i < before.Length; i++)
                if (!ReferenceEquals(Unwrap(before[i]), Unwrap(after[i]))) return false;
            return true;
        }

        public static Decision Classify(string command, long previousHistoryId, bool? lastRunStatus,
            HistoryInfo history, object[] before, object[] after, CommandInfo resolvedIgnoreCmdlet = null,
            bool? nativeErrorPreference = null, CommandInfo resolvedNative = null, int? nativeExitCode = null)
        {
            var ast = Parser.ParseInput(command ?? "", out var tokens, out var parseErrors);
            if (parseErrors.Length != 0) return Decision.StopParseError;

            // The latest history item must be the submitted command, not a stale
            // entry (even if the user repeated exactly the same command).
            bool fresh = IsFreshHistory(command, previousHistoryId, history);
            if (fresh)
            {
                if (history.ExecutionStatus == PipelineState.Stopped ||
                    history.ExecutionStatus == PipelineState.Stopping)
                    return Decision.StopInterrupted;
                if (history.ExecutionStatus == PipelineState.Failed)
                    return Decision.StopPipelineFailure;
            }

            if (IsNoOperation(tokens) && HasUnchangedErrors(before, after) &&
                (fresh ? history.ExecutionStatus == PipelineState.Completed : true))
                return Decision.ContinueNoOperation;

            // As before, successful or unknown status does not imply failure.
            // A positively identified parse or pipeline failure above wins.
            if (lastRunStatus == true) return Decision.ContinueSuccess;
            if (!lastRunStatus.HasValue) return Decision.ContinueUnknownStatus;
            if (!fresh || history.ExecutionStatus != PipelineState.Completed || before == null || after == null)
                return Decision.StopUnclassifiedFailure;

            var pipeline = GetSinglePipeline(ast);
            string name = null;
            var action = pipeline?.PipelineElements.Count == 1
                ? GetAction(pipeline.PipelineElements[0] as CommandAst, out name) : ExplicitAction.None;
            bool nativeContinuation = nativeErrorPreference == false && nativeExitCode.HasValue &&
                nativeExitCode.Value != 0 && resolvedNative is ApplicationInfo &&
                GetNativeCandidate(command) != null;
            if (pipeline == null && !nativeContinuation) return Decision.StopUnclassifiedFailure;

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
                    !IsExpectedPipelineError(record, history.Id, command, pipeline))
                    return Decision.StopUnclassifiedFailure;
            }

            // If the old error list vanished entirely, we cannot prove what
            // happened. This also catches most $Error.Clear()/rollover cases.
            if (before.Length > 0 && !sawOld) return Decision.StopUnclassifiedFailure;

            if (nativeContinuation && newCount == 0)
                return Decision.ContinueNativeExit;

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
