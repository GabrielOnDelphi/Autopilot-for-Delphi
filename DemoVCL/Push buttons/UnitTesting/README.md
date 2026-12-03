# GUI tests of the push-buttons demo, with no AI

This folder holds a DUnitX test project that drives the running push-buttons demo (`Autopilot.PushBtnsDemo.exe`, one folder up) and checks what the demo shows.
No AI and no MCP server take part.
The test EXE talks directly to the Autopilot bridge inside the demo, through a named pipe.

| File | What it is |
|---|---|
| `Autopilot.DemoTests.dproj`, `Autopilot.DemoTests.dpr` | The console DUnitX test runner |
| `DemoTests.Main.pas` | The tests: the class `TDemoTests` |

## How to run the tests

1. Build `..\Autopilot.PushBtnsDemo.dproj`.
   The demo EXE lands in `DemoVCL\Push buttons\`, where the tests look for it.
2. Build `Autopilot.DemoTests.dproj`.
3. Run `Autopilot.DemoTests.exe`.
   It starts the demo minimized, runs the tests, and closes the demo.
   Exit code 0: every test passed. Exit code 1: a test failed.

To test a demo EXE in another place, put its full path in the environment variable `AUTOPILOT_DEMO_EXE`.
An environment variable, not a command-line switch, because DUnitX stops at a switch it does not know.

## How one test works

```delphi
procedure TDemoTests.IncrementCountsUp;
var
  Before: Integer;
begin
  Before := StrToInt(App.GetText('frmMain.lblIncrement'));
  App.Click('frmMain.btnIncrement');
  Assert.AreEqual(IntToStr(Before + 1), App.GetText('frmMain.lblIncrement'));
end;
```

**`App`** is a field of `TDemoTests`, of type `TAutopilotApp`, from the unit `Autopilot.Client` (`Source\Client\Autopilot.Client.pas`).
Before the first test, `StartApp` (the `[SetupFixture]` method) calls `App := TAutopilotApp.Start(DemoExePath)`.
That call starts the demo EXE and waits until the Autopilot bridge inside it answers.
From then on, `App` is the remote control of the running demo.
After the last test, `CloseApp` (the `[TearDownFixture]` method) closes the demo and frees `App`.

Line by line:

1. `App.GetText('frmMain.lblIncrement')` reads the caption of the label `lblIncrement` from the running demo.
   The caption is a number (`'0'` at start), so `StrToInt` turns it into an integer.
2. `App.Click('frmMain.btnIncrement')` presses the button `btnIncrement`.
   The call returns only after the button's `OnClick` has run, so the label already shows the new number when the next line reads it.
3. `Assert.AreEqual(expected, actual)` is the DUnitX check: the label must now show the old number + 1.

The test reads the number first and does not expect a fixed `'1'`.
So it passes in any order, and also after other tests have already pressed the button.

Each method of `TAutopilotApp` sends the bridge the same command as the MCP tool of the same name (`get_text`, `click`).
When the bridge answers with an error (a wrong control name, an exception in `OnClick`), the method raises an exception, and DUnitX marks the test as failed.

## Write such tests for your own program

You can write them yourself, or ask your AI assistant to write them.
Every method, the exceptions and the rules are in `Source\Client\Autopilot.Client - how to write GUI tests without AI.md`, under the root of this repository.
Copy this test project as the start of your own, never start from an empty one.
