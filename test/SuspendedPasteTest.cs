using System;
using System.Linq;
using Microsoft.PowerShell;
using Xunit;

namespace Test
{
    public class SuspendedPasteTests
    {
        [Fact]
        public void CapturePreservesLiteralTextAndCountsStatements()
        {
            var capture = new SuspendedPaste.Capture();
            foreach (char c in "echo first")
                capture.Add(PSKeyInfo.From(c));
            capture.Add(Keys.Enter);
            capture.Add(Keys.Enter);
            capture.Add(PSKeyInfo.PasteLine("# comment", submit: true, bypassErrors: false));
            capture.Add(PSKeyInfo.PasteLine("echo 'a\tb'", submit: false, bypassErrors: false));
            var paste = capture.Finish();
            Assert.Equal("echo first\n\n# comment\necho 'a\tb'", paste.Text);
            Assert.Equal(4, paste.LineCount);
            Assert.Equal(2, paste.StatementCount);
        }

        [Fact]
        public void CaptureRejectsNonliteralAndOversizedInput()
        {
            var capture = new SuspendedPaste.Capture();
            capture.Add(PSKeyInfo.From('a'));
            capture.Add(Keys.CtrlC);
            Assert.Null(capture.Finish());
            capture = new SuspendedPaste.Capture();
            capture.Add(Keys.LeftArrow);
            Assert.Null(capture.Finish());
            capture = new SuspendedPaste.Capture();
            capture.Add(PSKeyInfo.PasteLine(new string('x', SuspendedPaste.Capture.MaxChars),
                submit: true, bypassErrors: false));
            Assert.Null(capture.Finish());
        }

        [Fact]
        public void BlockRecoveryNeverPermitsBlindResume()
        {
            var block = new SuspendedPaste("echo first\nthrow 'test'\necho last", reviewOnly: true);
            Assert.Equal(3, block.StatementCount);
            Assert.True(block.ReviewOnly);
            Assert.False(block.CanResume);
            Assert.True(new SuspendedPaste("echo last").CanResume);
            Assert.False(new SuspendedPaste("if ($true) {").CanResume);
        }

        [Fact]
        public void IncompleteInputHasNoStatementCount()
        {
            var paste = new SuspendedPaste("if ($true) {\n");
            Assert.Equal(1, paste.LineCount);
            Assert.Null(paste.StatementCount);
        }

        [Fact]
        public void PlanDoesNotSplitIfOrTryClauses()
        {
            const string conditional = "if ($false) {\n 'one'\n}\nelseif ($true) {\n 'two'\n}\nelse {\n 'three'\n}";
            const string guarded = "try {\n throw 'test'\n}\ncatch {\n 'handled'\n}\nfinally {\n 'done'\n}";
            string source = conditional + "\n\n" + guarded + "\necho last";
            var plan = SuspendedPaste.PlanLines(source, bypassErrors: false, useAst: true).ToArray();
            Assert.Equal(new[] { conditional, "", guarded, "echo last" }, plan.Select(p => p.PasteText).ToArray());
            Assert.Equal(new[] { true, true, true, false }, plan.Select(p => p.PasteSubmit).ToArray());
            Assert.All(plan, p => Assert.False(p.PasteBypassErrors));
            Assert.Equal(source, string.Concat(plan.Select(p => p.PasteText + (p.PasteSubmit ? "\n" : ""))));
        }

        [Fact]
        public void PlanKeepsOriginalLineBoundariesWithoutReliableAst()
        {
            var plan = SuspendedPaste.PlanLines("if ($true) {\n 'x'", bypassErrors: true, useAst: true).ToArray();
            Assert.Equal(2, plan.Length);
            Assert.True(plan[0].PasteSubmit);
            Assert.False(plan[1].PasteSubmit);
            Assert.All(plan, p => Assert.True(p.PasteBypassErrors));
        }
    }
}
