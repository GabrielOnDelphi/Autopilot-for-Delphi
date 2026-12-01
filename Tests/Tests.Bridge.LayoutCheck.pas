unit Tests.Bridge.LayoutCheck;

{=============================================================================================================
   2026.12.01
   www.GabrielMoraru.com
--------------------------------------------------------------------------------------------------------------
   - DUnitX tests for layout_check (VCL bridge): the layout of a form at 144 and 192 PPI, checked on a 96 PPI screen.
   - The test form plants two faults the way real code makes them: its OnResize sets pixel constants that are right at 96 PPI only.
       btnPlant.Left := ClientWidth - 80  - at 96 the 75 px button fits; at 144 it is 113 px wide and leaves the form.
       the second unnamed label gets a fixed width that fits its text at 96 only.
   - The first unnamed label is too narrow already at 96 (an old fault). The two labels have no name, so they must get two keys:
     with one key for both, the new fault of the second label hides behind the old fault of the first.
   - The tests need a 96 PPI screen: on another screen they are skipped (the check refuses a form that does not start at 96).
=============================================================================================================}

interface

uses
  System.JSON,
  Vcl.Forms,
  DUnitX.TestFramework;

type
  [TestFixture]
  TLayoutCheckTests = class
  private
    FPipeName   : String;
    FPipeCounter: Integer;
    FForm       : TForm;
    function  CallLayoutCheck(const AArgsJson: String): TJSONObject;
    function  FindFault(AList: TJSONArray; const AKind, AControl: String; APPI: Integer): Boolean;
    function  FormNode(ARoot: TJSONObject): TJSONObject;
    procedure NeedScreenAt96;
  public
    [SetupFixture]    procedure SetupFixture;
    [Setup]           procedure Setup;
    [TearDown]        procedure TearDown;
    [TearDownFixture] procedure TearDownFixture;

    [Test] procedure Test_LayoutCheck_PixelConstantInOnResize_IsANewFaultAt144And192;
    [Test] procedure Test_LayoutCheck_TwoUnnamedLabels_GetTwoKeys;
    [Test] procedure Test_LayoutCheck_FormGetsItsSizeAndPPIBack;
    [Test] procedure Test_LayoutCheck_Ppi_LeavesTheFormScaled_96ScalesItBack;
    [Test] procedure Test_LayoutCheck_FormWithScaledFalse_Returns32005;
    [Test] procedure Test_LayoutCheck_BadArguments_AreRefused;
  end;


implementation

uses
  Winapi.Windows,   // GetCurrentProcessId for the pipe name
  System.SysUtils, System.Classes,
  System.Generics.Collections,   // inlines TJSONArray.Count/Items
  Vcl.Controls, Vcl.StdCtrls, Vcl.ExtCtrls, Vcl.Graphics,
  Autopilot.Bridge.Core, Autopilot.Bridge.Vcl,
  Bridge.TestClient, Bridge.Tests;


const
  LayoutFormName  = 'LayoutForm';
  UnscaledName    = 'LayoutFormUnscaled';
  LabelText       = 'Text of the second label';

type
  { The form with the planted faults. }
  TLayoutForm = class(TForm)
  private
    FPlant : TButton;
    FLabel2: TLabel;
    FLabel2Width: Integer;   // the text width at 96 PPI + 6: a pixel constant, as code writes it
    procedure formResize(Sender: TObject);
  public
    constructor Create(AOwner: TComponent); override;
  end;


constructor TLayoutForm.Create(AOwner: TComponent);
var
  Pnl: TPanel;
  Lbl: TLabel;
begin
  inherited CreateNew(AOwner);
  Name := LayoutFormName;
  Caption := 'Layout check';

  FPlant := TButton.Create(Self);
  FPlant.Name    := 'btnPlant';
  FPlant.Caption := 'Go';
  FPlant.SetBounds(0, 8, 75, 25);
  FPlant.Parent  := Self;

  Pnl := TPanel.Create(Self);
  Pnl.Name    := 'pnlLabels';
  Pnl.Caption := '';
  Pnl.SetBounds(8, 48, 360, 60);
  Pnl.Parent  := Self;

  { The first unnamed label: 20 px for a long text, too narrow already at 96 PPI }
  Lbl := TLabel.Create(Self);
  Lbl.AutoSize := FALSE;
  Lbl.Caption  := 'A text far wider than twenty pixels';
  Lbl.SetBounds(4, 4, 20, 17);
  Lbl.Parent   := Pnl;

  { The second unnamed label: its width is set in OnResize }
  FLabel2 := TLabel.Create(Self);
  FLabel2.AutoSize := FALSE;
  FLabel2.Caption  := LabelText;
  FLabel2.SetBounds(4, 30, 100, 17);
  FLabel2.Parent   := Pnl;
  Canvas.Font := FLabel2.Font;
  FLabel2Width := Canvas.TextWidth(LabelText) + 6;

  OnResize := formResize;
  ClientWidth  := 400;
  ClientHeight := 140;
  formResize(Self);
end;


procedure TLayoutForm.formResize(Sender: TObject);
begin
  FPlant.Left   := ClientWidth - 80;
  FLabel2.Width := FLabel2Width;
end;


{ TLayoutCheckTests }

procedure TLayoutCheckTests.SetupFixture;
begin
  FPipeCounter := 0;
end;


procedure TLayoutCheckTests.Setup;
begin
  FForm := TLayoutForm.Create(NIL);
  Inc(FPipeCounter);
  FPipeName := '\\.\pipe\AutopilotTestLayoutCheck.' + IntToStr(GetCurrentProcessId) + '.' + IntToStr(FPipeCounter);
  StartBridgeOnPipe(FPipeName);
end;


procedure TLayoutCheckTests.TearDown;
begin
  StopBridge;
  FreeAndNil(FForm);
end;


procedure TLayoutCheckTests.TearDownFixture;
begin
end;


procedure TLayoutCheckTests.NeedScreenAt96;
begin
  if FForm.PixelsPerInch <> 96
  then Assert.Pass('Skipped: the test form starts at ' + IntToStr(FForm.PixelsPerInch) + ' PPI, the layout check needs a 96 PPI screen');
end;


{ Sends layout_check with the arguments AArgsJson and returns the whole answer (the caller frees it). }
function TLayoutCheckTests.CallLayoutCheck(const AArgsJson: String): TJSONObject;
var
  Root: TJSONObject;
  PipeName, ArgsJson: String;
begin
  PipeName := FPipeName;
  ArgsJson := AArgsJson;
  Root := NIL;
  RunOnWorkerAndPump(
    procedure
    var
      Client: TBridgeTestClient;
      Args: TJSONObject;
    begin
      Args := TJSONObject.ParseJSONValue(ArgsJson) as TJSONObject;   // Call owns Args from here
      Client := TBridgeTestClient.Create;
      try
        if not Client.ConnectAndHandshake(PipeName, 2000) then
          begin
            FreeAndNil(Args);
            Assert.Fail('connect to ' + PipeName + ' failed');
          end;
        Root := Client.Call(1, 'layout_check', Args);
      finally
        FreeAndNil(Client);
      end;
    end, 30000);
  Result := Root;
end;


function TLayoutCheckTests.FormNode(ARoot: TJSONObject): TJSONObject;
var
  Forms: TJSONArray;
begin
  Assert.IsTrue(ARoot.GetValue<Boolean>('ok'), 'ok: ' + ARoot.ToJSON);
  Forms := ARoot.GetValue<TJSONArray>('result.forms');
  Assert.AreEqual(1, Forms.Count, 'one form node: ' + ARoot.ToJSON);
  Result := Forms.Items[0] as TJSONObject;
end;


{ TRUE when AList holds a fault of that kind and control (and that PPI, when APPI > 0). }
function TLayoutCheckTests.FindFault(AList: TJSONArray; const AKind, AControl: String; APPI: Integer): Boolean;
var
  i: Integer;
  F: TJSONObject;
begin
  for i := 0 to AList.Count - 1 do
    begin
      F := AList.Items[i] as TJSONObject;
      if (F.GetValue<String>('kind') = AKind) and (F.GetValue<String>('control') = AControl)
      and ((APPI = 0) or (F.GetValue<Integer>('ppi') = APPI))
      then EXIT(TRUE);
    end;
  Result := FALSE;
end;


procedure TLayoutCheckTests.Test_LayoutCheck_PixelConstantInOnResize_IsANewFaultAt144And192;
var
  Root, Node: TJSONObject;
begin
  NeedScreenAt96;
  Root := CallLayoutCheck('{"form":"' + LayoutFormName + '"}');
  try
    Node := FormNode(Root);
    Assert.IsFalse(FindFault(Node.GetValue<TJSONArray>('old'), 'OUTSIDE', LayoutFormName + '.btnPlant', 0), 'btnPlant fits at 96: ' + Node.ToJSON);
    Assert.IsTrue(FindFault(Node.GetValue<TJSONArray>('faults'), 'OUTSIDE', LayoutFormName + '.btnPlant', 144), 'btnPlant outside at 144: ' + Node.ToJSON);
    Assert.IsTrue(FindFault(Node.GetValue<TJSONArray>('faults'), 'OUTSIDE', LayoutFormName + '.btnPlant', 192), 'btnPlant outside at 192: ' + Node.ToJSON);
    Assert.IsTrue(Node.GetValue<Integer>('newFaults') >= 2, 'newFaults counts them: ' + Node.ToJSON);
  finally
    FreeAndNil(Root);
  end;
end;


{ Red before the key fix: both labels were keyed <TLabel>, so the new fault of the second one matched the old fault of the first. }
procedure TLayoutCheckTests.Test_LayoutCheck_TwoUnnamedLabels_GetTwoKeys;
var
  Root, Node: TJSONObject;
begin
  NeedScreenAt96;
  Root := CallLayoutCheck('{"form":"' + LayoutFormName + '"}');
  try
    Node := FormNode(Root);
    Assert.IsTrue(FindFault(Node.GetValue<TJSONArray>('old'), 'TEXT_WIDE', LayoutFormName + '.pnlLabels.<TLabel#1>', 0), 'the first label is an old fault: ' + Node.ToJSON);
    Assert.IsFalse(FindFault(Node.GetValue<TJSONArray>('old'), 'TEXT_WIDE', LayoutFormName + '.pnlLabels.<TLabel#2>', 0), 'the second label fits at 96: ' + Node.ToJSON);
    Assert.IsTrue(FindFault(Node.GetValue<TJSONArray>('faults'), 'TEXT_WIDE', LayoutFormName + '.pnlLabels.<TLabel#2>', 144), 'the second label is a new fault at 144: ' + Node.ToJSON);
  finally
    FreeAndNil(Root);
  end;
end;


procedure TLayoutCheckTests.Test_LayoutCheck_FormGetsItsSizeAndPPIBack;
var
  Root: TJSONObject;
  W, H: Integer;
begin
  NeedScreenAt96;
  W := FForm.ClientWidth;
  H := FForm.ClientHeight;
  Root := CallLayoutCheck('{"form":"' + LayoutFormName + '"}');
  try
    FormNode(Root);
  finally
    FreeAndNil(Root);
  end;
  Assert.AreEqual(96, FForm.PixelsPerInch, 'PixelsPerInch');
  Assert.AreEqual(W, FForm.ClientWidth, 'ClientWidth');
  Assert.AreEqual(H, FForm.ClientHeight, 'ClientHeight');
  Assert.AreEqual(W - 80, (FForm.FindComponent('btnPlant') as TControl).Left, 'btnPlant.Left');
end;


procedure TLayoutCheckTests.Test_LayoutCheck_Ppi_LeavesTheFormScaled_96ScalesItBack;
var
  Root: TJSONObject;
  W: Integer;
begin
  NeedScreenAt96;
  W := FForm.ClientWidth;
  Root := CallLayoutCheck('{"form":"' + LayoutFormName + '","ppi":144}');
  try
    Assert.IsTrue(Root.GetValue<Boolean>('ok'), Root.ToJSON);
    Assert.AreEqual(96,  Root.GetValue<Integer>('result.ppiBefore'), 'ppiBefore');
    Assert.AreEqual(144, Root.GetValue<Integer>('result.ppi'), 'ppi');
  finally
    FreeAndNil(Root);
  end;
  Assert.AreEqual(144, FForm.PixelsPerInch, 'the form stays at 144');
  Assert.AreEqual(MulDiv(W, 144, 96), FForm.ClientWidth, 'its client width is scaled, not reset to a design size');

  Root := CallLayoutCheck('{"form":"' + LayoutFormName + '","ppi":96}');
  FreeAndNil(Root);
  Assert.AreEqual(96, FForm.PixelsPerInch, 'back at 96');
  Assert.AreEqual(W, FForm.ClientWidth, 'client width back');
end;


{ ScaleForPPI does nothing on a form with Scaled = False: the check must say so, never answer "no new faults". }
procedure TLayoutCheckTests.Test_LayoutCheck_FormWithScaledFalse_Returns32005;
var
  Unscaled: TForm;
  Root: TJSONObject;
begin
  NeedScreenAt96;
  Unscaled := TForm.CreateNew(NIL);
  try
    Unscaled.Name   := UnscaledName;
    Unscaled.Scaled := FALSE;
    Root := CallLayoutCheck('{"form":"' + UnscaledName + '"}');
    try
      Assert.IsNull(GetOkResult(Root), Root.ToJSON);
      Assert.AreEqual(ErrUnsupportedAction, GetErrorCode(Root), Root.ToJSON);
    finally
      FreeAndNil(Root);
    end;
  finally
    FreeAndNil(Unscaled);
  end;
end;


procedure TLayoutCheckTests.Test_LayoutCheck_BadArguments_AreRefused;

  procedure Expect(const AArgs: String; ACode: Integer);
  var
    Root: TJSONObject;
  begin
    Root := CallLayoutCheck(AArgs);
    try
      Assert.IsNull(GetOkResult(Root), AArgs + ' -> ' + Root.ToJSON);
      Assert.AreEqual(ACode, GetErrorCode(Root), AArgs + ' -> ' + Root.ToJSON);
    finally
      FreeAndNil(Root);
    end;
  end;

begin
  Expect('{}', ErrInvalidRequest);
  Expect('{"form":5}', ErrInvalidRequest);
  Expect('{"form":"' + LayoutFormName + '","ppi":1000}', ErrInvalidRequest);
  Expect('{"form":"' + LayoutFormName + '","ppi":"x"}', ErrInvalidRequest);
  Expect('{"form":"*","ppi":144}', ErrInvalidRequest);
  Expect('{"form":"NoSuchForm"}', ErrNotFound);
end;


initialization
  TDUnitX.RegisterTestFixture(TLayoutCheckTests);

end.
