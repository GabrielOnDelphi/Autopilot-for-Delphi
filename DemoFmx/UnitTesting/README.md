# GUI tests of the FMX demo, with no AI

This folder holds a DUnitX test project that drives the running FMX demo (`Autopilot.DemoFmx.exe`, one folder up) on Windows and checks what the demo shows.
No AI and no MCP server take part.
The test EXE talks directly to the Autopilot bridge inside the demo, through a named pipe.
Eight tests are the same as the VCL demo tests in `DemoVCL\Push buttons\UnitTesting\`, with the FMX names and texts.
Four more are FMX only (`ListTreeAt_*`): `list_tree` with `x`, `y` must name the control drawn at that pixel inside a scrolled scroll box, on a list box item and on an empty tab page.
They use `App.Call` for `list_tree` and two demo commands for `call_method` (`demo.scrollFixture`, `demo.absoluteRect`).

| File | What it is |
|---|---|
| `Autopilot.DemoFmxTests.dproj`, `Autopilot.DemoFmxTests.dpr` | The console DUnitX test runner |
| `DemoFmxTests.Main.pas` | The tests: the class `TDemoFmxTests` |

## How to run the tests

1. Build `..\Autopilot.DemoFmx.dproj` for Win32.
   The demo EXE lands in `DemoFmx\`, where the tests look for it.
2. Build `Autopilot.DemoFmxTests.dproj`.
3. Run `Autopilot.DemoFmxTests.exe`.
   It starts the demo minimized, runs the tests, and closes the demo.
   Exit code 0: every test passed. Exit code 1: a test failed.

To test a demo EXE in another place, put its full path in the environment variable `AUTOPILOT_DEMOFMX_EXE`.
An environment variable, not a command-line switch, because DUnitX stops at a switch it does not know.

## How one test works

```delphi
procedure TDemoFmxTests.IncrementCountsUp;
var
  Before: Integer;
begin
  Before := StrToInt(App.GetText('frmFmxMain.lblCounter'));
  App.Click('frmFmxMain.btnIncrement');
  Assert.AreEqual(IntToStr(Before + 1), App.GetText('frmFmxMain.lblCounter'));
end;
```

**`App`** is a field of `TDemoFmxTests`, of type `TAutopilotApp`, from the unit `Autopilot.Client` (`Source\Client\Autopilot.Client.pas`).
Before the first test, `StartApp` (the `[SetupFixture]` method) calls `App := TAutopilotApp.Start(DemoExePath)`.
That call starts the demo EXE and waits until the Autopilot bridge inside it answers.
From then on, `App` is the remote control of the running demo.
After the last test, `CloseApp` (the `[TearDownFixture]` method) closes the demo and frees `App`.

Line by line:

1. `App.GetText('frmFmxMain.lblCounter')` reads the text of the label `lblCounter` from the running demo.
   The text is a number (`'0'` at start), so `StrToInt` turns it into an integer.
2. `App.Click('frmFmxMain.btnIncrement')` presses the button `btnIncrement`.
   The call returns only after the button's `OnClick` has run, so the label already shows the new number when the next line reads it.
3. `Assert.AreEqual(expected, actual)` is the DUnitX check: the label must now show the old number + 1.

The test reads the number first and does not expect a fixed `'1'`.
So it passes in any order, and also after other tests have already pressed the button.

Each method of `TAutopilotApp` sends the bridge the same command as the MCP tool of the same name (`get_text`, `click`).
When the bridge answers with an error (a wrong control name, an exception in `OnClick`), the method raises an exception, and DUnitX marks the test as failed.

## The one test that differs from VCL: a modal dialog

`ModalDialogIsDismissed` clicks a button whose `OnClick` opens a modal dialog box.
The click cannot return while the box is open, so the test clicks with a short timeout (`App.Click('frmFmxMain.btnDialog', 1, 500)`) and expects the error `ErrMainThreadBlocked` (-32004).
Then `App.DismissDialog('cancel')` closes the box, and the test checks the label that shows how the box was closed.
The VCL tests do the same job with `ClickAsync`, which returns before the click runs.

## Write such tests for your own program

You can write them yourself, or ask your AI assistant to write them.
Every method, the exceptions and the rules are in `Source\Client\Autopilot.Client - how to write GUI tests without AI.md`, under the root of this repository.
Copy this test project as the start of your own, never start from an empty one.
