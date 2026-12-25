program OrderCalc;

{=============================================================================================================
   2026.12.21
   www.GabrielMoraru.com
--------------------------------------------------------------------------------------------------------------
   OrderCalc - a demo for Autopilot for Delphi: it computes the price of one order.
   What it should do: Specification.md beside this file.
   It saves no state, so nothing of one run reaches the next.

   AUTOPILOT must be in the project's conditional defines (the Debug config has it), otherwise StartBridge
   is a no-op and the bridge units only contribute their (always-compiling) INTERFACE.
=============================================================================================================}

uses
  Vcl.Forms,
  FormMain in 'FormMain.pas' {frmMain},
  Autopilot.Bridge.Vcl in '..\..\Source\Bridge\Autopilot.Bridge.Vcl.pas';

{$R *.res}

begin
  Application.Initialize;
  Application.MainFormOnTaskbar:= TRUE;
  Application.CreateForm(TfrmMain, frmMain);
  { Via Autopilot, an AI can run and test this program for you. For example, add an order line and check the total. }
  Autopilot.Bridge.Vcl.StartBridge;
  Application.Run;
end.
