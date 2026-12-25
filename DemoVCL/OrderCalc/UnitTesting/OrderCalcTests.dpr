program OrderCalcTests;

{=============================================================================================================
   2026.12.21
   www.GabrielMoraru.com
--------------------------------------------------------------------------------------------------------------
   - Console DUnitX runner of the OrderCalc tests (OrderCalcTests.Main.pas): one test per rule of how
     OrderCalc should behave, driven through Autopilot.Client, with no AI
   - Exit code 0 when every test passed, non-zero when a test failed or the runner could not start
   - --xmlfile:<path> names the NUnit XML result file (DUnitX creates a missing folder); without it DUnitX writes
     dunitx-results.xml beside this EXE
   - Build OrderCalc (..\OrderCalc.dproj) first: the tests start ..\OrderCalc.exe
     (where they look: OrderCalcExePath in OrderCalcTests.Main.pas)
=============================================================================================================}

{$APPTYPE CONSOLE}
{$STRONGLINKTYPES ON}

uses
  System.SysUtils,
  DUnitX.Loggers.Console,
  DUnitX.Loggers.Xml.NUnit,
  DUnitX.TestFramework,
  Autopilot.Bridge.Core  in '..\..\..\Source\Bridge\Autopilot.Bridge.Core.pas',
  Autopilot.Bridge.Log   in '..\..\..\Source\Bridge\Autopilot.Bridge.Log.pas',
  Autopilot.Client       in '..\..\..\Source\Client\Autopilot.Client.pas',
  OrderCalcTests.Main    in 'OrderCalcTests.Main.pas';

var
  Runner : ITestRunner;
  Results: IRunResults;

begin
  ReportMemoryLeaksOnShutdown := TRUE;   // a console program writes the leak report to stderr, never a box
  try
    TDUnitX.CheckCommandLine;
    Runner := TDUnitX.CreateRunner;
    Runner.AddLogger(TDUnitXConsoleLogger.Create(TRUE));
    Runner.AddLogger(TDUnitXXMLNUnitFileLogger.Create(TDUnitX.Options.XMLOutputFile));   // '' = DUnitX's default file
    Runner.FailsOnNoAsserts := TRUE;   // a test that asserts nothing fails

    Results := Runner.Execute;
    if not Results.AllPassed then
      System.ExitCode := EXIT_ERRORS;
  except
    on E: Exception do
    begin
      System.Writeln(E.ClassName, ': ', E.Message);
      { The runner could not start (a bad switch, an XML file that cannot be created) or crashed: a build server
        must not read that as "all passed". CheckCommandLine has already set EXIT_OPTIONS_ERROR for a bad switch. }
      if System.ExitCode = EXIT_OK then
        System.ExitCode := EXIT_ERRORS;
    end;
  end;
end.
