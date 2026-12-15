# Diagnose

1. **See it fail.** Reproduce it with the smallest command, or read the log of the real failure. Keep the exact failing lines.
2. **Split the causes.** Name the two or three causes that fit the evidence and run the one check whose result separates them.
3. **Follow it back** to the first place where the state goes wrong, and fix it there.
4. **After two failed fixes**, the idea behind them is wrong. Test that idea directly before a third.
5. **Keep the reproduction** as the regression test where the project has tests, then go back to the size table for the fix.

When the user asked only why it happens, answer with the cause and the evidence, and change nothing.
