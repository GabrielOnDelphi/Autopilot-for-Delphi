unit Tests.Bridge.SendKeys;

{=============================================================================================================
   2026.12.07
   www.GabrielMoraru.com
--------------------------------------------------------------------------------------------------------------
   - DUnitX tests for the VCL bridge command send_keys: OnKeyDown with the Shift state of a chord, typed text
     (one OnKeyPress per character), an action ShortCut, the Default button on Enter, the Cancel button on
     Escape, an unknown key name, a disabled control, a control that cannot take the focus, the keyboard
     state restored after the call, text typed into an editing TStringGrid (the grid posts each
     character to its in-place editor, a child window), and Alt+F4 that closes an open modal form
     (path on the form, path on one of its controls, no path).
   - Two synthetic forms, and a modal form opened per Alt+F4 test, shown off-screen with WS_EX_NOACTIVATE (a control must be showing to take the focus,
     and the forms must not take the focus from the user's own window).
   - Every test talks to the bridge over a real pipe, through TBridgeTestClient.
=============================================================================================================}

interface

uses
  Vcl.Forms,
  DUnitX.TestFramework;

type
  [TestFixture]
  TSendKeysTests = class
  private
    FPipeName   : String;
    FPipeCounter: Integer;
    FKeys       : TForm;    // TKeysForm 'KeysForm'
    FAct        : TForm;    // TKeysActionForm 'KeysActionForm'
  public
    [SetupFixture]    procedure SetupFixture;
    [Setup]           procedure Setup;
    [TearDown]        procedure TearDown;
    [TearDownFixture] procedure TearDownFixture;

    [Test] procedure Test_SendKeys_CtrlS_OnKeyDownGetsKeyAndShift;
    [Test] procedure Test_SendKeys_TextTypesIntoEditOneKeyPressPerChar;
    [Test] procedure Test_SendKeys_ActionShortCutRunsOnExecute;
    [Test] procedure Test_SendKeys_EnterClicksDefaultButton;
    [Test] procedure Test_SendKeys_EnterAfterAnotherButtonHadFocus;
    [Test] procedure Test_SendKeys_EscapeClicksCancelButton;
    [Test] procedure Test_SendKeys_UnknownKeyNameRejectedAndNothingSent;
    [Test] procedure Test_SendKeys_DisabledControlRejected;
    [Test] procedure Test_SendKeys_LabelCannotTakeFocus;
    [Test] procedure Test_SendKeys_CtrlIsUpAfterTheCall;
    [Test] procedure Test_SendKeys_TextIntoEditingStringGridLandsInCell;
    [Test] procedure Test_SendKeys_AltF4_PathOnModalForm_ClosesIt;
    [Test] procedure Test_SendKeys_AltF4_PathOnEditOfModalForm_ClosesIt;
    [Test] procedure Test_SendKeys_AltF4_NoPath_GoesToTheModalForm;
    [Test] procedure Test_Click_ModeMessageOnMinimizedForm;
  end;


implementation

uses
  Winapi.Windows, Winapi.Messages,
  System.SysUtils, System.Classes, System.SyncObjs, System.JSON, System.Actions, System.UITypes,
  Vcl.Controls, Vcl.StdCtrls, Vcl.ActnList, Vcl.Menus, Vcl.Grids,
  Autopilot.Bridge.Core, Autopilot.Bridge.Vcl,
  Bridge.TestClient, Bridge.Tests;


type
  { A form that is shown but never activated and never raised: off-screen, WS_EX_NOACTIVATE, no SetZOrder. }
  TQuietForm = class(TForm)
  protected
    procedure CreateParams(var Params: TCreateParams); override;
    procedure SetZOrder(TopMost: Boolean); override;
  public
    procedure ShowQuietly;
  end;

  TKeysForm = class(TQuietForm)
  public
    EdtKeys      : TEdit;
    EdtOff       : TEdit;      // disabled
    LblInfo      : TLabel;
    BtnOk        : TButton;    // Default
    BtnCancel    : TButton;    // Cancel
    LastKey      : Word;
    LastShift    : TShiftState;
    KeyDownCount : Integer;
    KeyPressCount: Integer;
    OkClicks     : Integer;
    CancelClicks : Integer;
    constructor Create(AOwner: TComponent); override;
    procedure EdtKeysKeyDown(Sender: TObject; var Key: Word; Shift: TShiftState);
    procedure EdtKeysKeyPress(Sender: TObject; var Key: Char);
    procedure BtnOkClick(Sender: TObject);
    procedure BtnCancelClick(Sender: TObject);
  end;

  TKeysActionForm = class(TQuietForm)
  public
    EdtAct    : TEdit;
    GrdCells  : TStringGrid;   // goEditing; on this form because it has no Default button that Enter would click
    ActList   : TActionList;
    ActSave   : TAction;       // ShortCut Ctrl+S
    SaveRuns  : Integer;
    constructor Create(AOwner: TComponent); override;
    procedure ActSaveExecute(Sender: TObject);
  end;

  { The form that the Alt+F4 tests open with ShowModal. Never activated (TQuietForm), as the modal form of an app that is not the foreground app. }
  TKeysModalForm = class(TQuietForm)
  private
    procedure WMSysCommand(var Message: TWMSysCommand); message WM_SYSCOMMAND;
  public
    EdtModal : TEdit;
    CloseCmds: Integer;   // WM_SYSCOMMAND SC_CLOSE messages that reached this form
    OnShown  : TProc;
    constructor Create(AOwner: TComponent); override;
    procedure FormShown(Sender: TObject);
  end;

  { What one Alt+F4, sent to an open modal form, did. }
  TAltF4Outcome = record
    Shown       : Boolean;   // the modal form opened
    Error       : String;    // not empty: send_keys did not answer ok
    Target      : String;    // the 'target' field of the answer
    ClosedByKeys: Boolean;   // ShowModal returned before the test had to post WM_CLOSE
    ModalRes    : Integer;
    CloseCmds   : Integer;
  end;


procedure TQuietForm.CreateParams(var Params: TCreateParams);
begin
  inherited;
  Params.ExStyle := Params.ExStyle or WS_EX_NOACTIVATE or WS_EX_TOOLWINDOW;
end;


procedure TQuietForm.SetZOrder(TopMost: Boolean);
begin
  // Never raise the window: TCustomForm.Show ends in BringToFront.
end;


procedure TQuietForm.ShowQuietly;
begin
  Position := poDesigned;
  SetBounds(-20000, -20000, 300, 200);
  Visible := TRUE;
end;


constructor TKeysForm.Create(AOwner: TComponent);
begin
  inherited CreateNew(AOwner);
  Name    := 'KeysForm';
  Caption := 'Keys';

  EdtKeys := TEdit.Create(Self);
  EdtKeys.Name       := 'edtKeys';
  EdtKeys.Parent     := Self;
  EdtKeys.OnKeyDown  := EdtKeysKeyDown;
  EdtKeys.OnKeyPress := EdtKeysKeyPress;

  EdtOff := TEdit.Create(Self);
  EdtOff.Name    := 'edtOff';
  EdtOff.Parent  := Self;
  EdtOff.Top     := 30;
  EdtOff.Text    := '';
  EdtOff.Enabled := FALSE;

  LblInfo := TLabel.Create(Self);
  LblInfo.Name    := 'lblInfo';
  LblInfo.Parent  := Self;
  LblInfo.Top     := 60;
  LblInfo.Caption := 'info';

  BtnOk := TButton.Create(Self);
  BtnOk.Name    := 'btnOk';
  BtnOk.Parent  := Self;
  BtnOk.Top     := 90;
  BtnOk.Default := TRUE;
  BtnOk.OnClick := BtnOkClick;

  BtnCancel := TButton.Create(Self);
  BtnCancel.Name    := 'btnCancel';
  BtnCancel.Parent  := Self;
  BtnCancel.Top     := 120;
  BtnCancel.Cancel  := TRUE;
  BtnCancel.OnClick := BtnCancelClick;
end;


procedure TKeysForm.EdtKeysKeyDown(Sender: TObject; var Key: Word; Shift: TShiftState);
begin
  LastKey   := Key;
  LastShift := Shift;
  Inc(KeyDownCount);
end;


procedure TKeysForm.EdtKeysKeyPress(Sender: TObject; var Key: Char);
begin
  Inc(KeyPressCount);
end;


procedure TKeysForm.BtnOkClick(Sender: TObject);
begin
  Inc(OkClicks);
end;


procedure TKeysForm.BtnCancelClick(Sender: TObject);
begin
  Inc(CancelClicks);
end;


constructor TKeysActionForm.Create(AOwner: TComponent);
begin
  inherited CreateNew(AOwner);
  Name    := 'KeysActionForm';
  Caption := 'Keys action';

  EdtAct := TEdit.Create(Self);
  EdtAct.Name   := 'edtAct';
  EdtAct.Parent := Self;
  EdtAct.Text   := '';     // a TEdit created in code takes its Name as Text

  GrdCells := TStringGrid.Create(Self);
  GrdCells.Name      := 'grdCells';
  GrdCells.Parent    := Self;
  GrdCells.Top       := 30;
  GrdCells.ColCount  := 2;
  GrdCells.RowCount  := 2;
  GrdCells.FixedCols := 0;
  GrdCells.FixedRows := 0;
  GrdCells.Options   := GrdCells.Options + [goEditing];

  ActList := TActionList.Create(Self);
  ActList.Name := 'alKeys';

  ActSave := TAction.Create(Self);
  ActSave.Name       := 'actSave';
  ActSave.ShortCut   := ShortCut(Ord('S'), [ssCtrl]);
  ActSave.OnExecute  := ActSaveExecute;
  ActSave.ActionList := ActList;
end;


procedure TKeysActionForm.ActSaveExecute(Sender: TObject);
begin
  Inc(SaveRuns);
end;


constructor TKeysModalForm.Create(AOwner: TComponent);
begin
  inherited CreateNew(AOwner);
  Name     := 'KeysModalForm';
  Caption  := 'Keys modal';
  Position := poDesigned;
  SetBounds(-20000, -20000, 300, 200);

  EdtModal := TEdit.Create(Self);
  EdtModal.Name   := 'edtModal';
  EdtModal.Parent := Self;
  EdtModal.Text   := '';
  OnShow := FormShown;
end;


procedure TKeysModalForm.FormShown(Sender: TObject);
begin
  if Assigned(OnShown)
  then OnShown();
end;


procedure TKeysModalForm.WMSysCommand(var Message: TWMSysCommand);
begin
  if Message.CmdType and $FFF0 = SC_CLOSE
  then Inc(CloseCmds);
  inherited;
end;


{ Helpers --------------------------------------------------------------- }

function KeysArgs(const APath, AKeys, AText: String): TJSONObject;
begin
  Result := TJSONObject.Create;
  if APath <> '' then Result.AddPair('path', APath);
  if AKeys <> '' then Result.AddPair('keys', AKeys);
  if AText <> '' then Result.AddPair('text', AText);
end;


// One request/response round trip on a worker thread while this thread pumps the bridge's queue. The caller frees the result.
function CallBridge(const APipeName, ACmd: String; AArgs: TJSONObject): TJSONObject;
var
  Root: TJSONObject;
  PipeName, Cmd: String;
  Args: TJSONObject;
begin
  Root     := NIL;
  PipeName := APipeName;
  Cmd      := ACmd;
  Args     := AArgs;
  RunOnWorkerAndPump(
    procedure
    var Client: TBridgeTestClient;
    begin
      Client := TBridgeTestClient.Create;
      try
        if not Client.ConnectAndHandshake(PipeName, 2000) then
        begin
          FreeAndNil(Args);
          Assert.Fail('connect to ' + PipeName + ' failed');
        end;
        Root := Client.Call(1, Cmd, Args);
      finally
        FreeAndNil(Client);
      end;
    end, 5000);
  Result := Root;
end;


function ErrorMessageOf(ARoot: TJSONObject): String;
var
  V: TJSONValue;
begin
  Result := '';
  if ARoot = NIL then exit('(no response)');
  V := ARoot.GetValue('error');
  if V is TJSONObject then
  begin
    V := TJSONObject(V).GetValue('message');
    if V is TJSONString then
      Result := TJSONString(V).Value;
  end;
end;


// Sends send_keys and asserts success. Returns the 'target' field.
function SendKeysOk(const APipeName, APath, AKeys, AText: String): String;
var
  Root, R: TJSONObject;
  V: TJSONValue;
begin
  Result := '';
  Root := CallBridge(APipeName, 'send_keys', KeysArgs(APath, AKeys, AText));
  try
    R := GetOkResult(Root);
    Assert.IsNotNull(R, 'send_keys failed: ' + ErrorMessageOf(Root));
    V := R.GetValue('target');
    if V is TJSONString then
      Result := TJSONString(V).Value;
    Assert.AreEqual('keymessages', (R.GetValue('via') as TJSONString).Value, 'via');
  finally
    FreeAndNil(Root);
  end;
end;


{ Opens a TKeysModalForm with ShowModal from a queued procedure (the way a click with mode=message opens one), sends Alt+F4 to APath (empty = no path) and reports what happened.
  A form that Alt+F4 left open is closed with WM_CLOSE, so the test cannot hang inside ShowModal. }
function AltF4OnModal(const APipeName, APath: String): TAltF4Outcome;
var
  ShownEvent, ClosedEvent: TEvent;
  PipeName, Path, Target, Error: String;
  ModalHwnd: HWND;
  ModalRes, CloseCmds: Integer;
  WasShown, ClosedByKeys: Boolean;
begin
  PipeName     := APipeName;
  Path         := APath;
  Target       := '';
  Error        := '';
  ModalHwnd    := 0;
  ModalRes     := 0;
  CloseCmds    := 0;
  WasShown     := FALSE;
  ClosedByKeys := FALSE;
  ShownEvent  := TEvent.Create(NIL, TRUE, FALSE, '');
  ClosedEvent := TEvent.Create(NIL, TRUE, FALSE, '');
  try
    TThread.ForceQueue(NIL,
      procedure
      var Modal: TKeysModalForm;
      begin
        Modal := TKeysModalForm.Create(NIL);
        try
          Modal.OnShown :=
            procedure
            begin
              ModalHwnd := Modal.Handle;   // written before the event is set, so the worker reads it after its WaitFor
              ShownEvent.SetEvent;
            end;
          ModalRes  := Modal.ShowModal;
          CloseCmds := Modal.CloseCmds;
        finally
          FreeAndNil(Modal);
          ClosedEvent.SetEvent;
        end;
      end);

    RunOnWorkerAndPump(
      procedure
      var
        Client: TBridgeTestClient;
        Resp, R: TJSONObject;
        V: TJSONValue;
      begin
        if ShownEvent.WaitFor(3000) <> wrSignaled then EXIT;
        WasShown := TRUE;
        try
          Client := TBridgeTestClient.Create;
          try
            if Client.ConnectAndHandshake(PipeName, 2000)
            then
              begin
                Resp := Client.Call(1, 'send_keys', KeysArgs(Path, 'Alt+F4', ''), 2000);
                try
                  R := GetOkResult(Resp);
                  if R = NIL
                  then Error := '(error) ' + ErrorMessageOf(Resp)
                  else
                    begin
                      V := R.GetValue('target');
                      if V is TJSONString
                      then Target := TJSONString(V).Value;
                    end;
                finally
                  FreeAndNil(Resp);
                end;
              end
            else Error := 'connect to ' + PipeName + ' failed';
          finally
            FreeAndNil(Client);
          end;
          ClosedByKeys := ClosedEvent.WaitFor(1500) = wrSignaled;
        finally
          if not ClosedByKeys then
            begin
              PostMessage(ModalHwnd, WM_CLOSE, 0, 0);
              ClosedEvent.WaitFor(3000);
            end;
        end;
      end, 12000);
  finally
    FreeAndNil(ClosedEvent);
    FreeAndNil(ShownEvent);
  end;

  Result.Shown        := WasShown;
  Result.Error        := Error;
  Result.Target       := Target;
  Result.ClosedByKeys := ClosedByKeys;
  Result.ModalRes     := ModalRes;
  Result.CloseCmds    := CloseCmds;
end;


// Asserts that the Alt+F4 of AltF4OnModal went to ATarget (or, when ATargetIsPrefix, to a control under it) and closed the modal form.
procedure AssertAltF4Closed(const AOutcome: TAltF4Outcome; const ATarget: String; ATargetIsPrefix: Boolean);
var
  Info: String;
begin
  Info := ' (target "' + AOutcome.Target + '", WM_SYSCOMMAND SC_CLOSE reached the modal form ' + IntToStr(AOutcome.CloseCmds) + ' times)';
  Assert.IsTrue(AOutcome.Shown, 'the modal form must open');
  Assert.AreEqual('', AOutcome.Error, 'send_keys Alt+F4 must answer ok');
  if ATargetIsPrefix
  then Assert.AreEqual(ATarget, Copy(AOutcome.Target, 1, Length(ATarget)), 'the keys must go to the open modal form' + Info)
  else Assert.AreEqual(ATarget, AOutcome.Target, 'target');
  Assert.IsTrue(AOutcome.ClosedByKeys, 'Alt+F4 must close the modal form' + Info);
  Assert.AreEqual(Integer(mrCancel), AOutcome.ModalRes, 'a modal form closed by Alt+F4 returns mrCancel' + Info);
end;


{ TSendKeysTests --------------------------------------------------------- }

procedure TSendKeysTests.SetupFixture;
begin
  FPipeCounter := 0;
  FKeys := TKeysForm.Create(NIL);
  FAct  := TKeysActionForm.Create(NIL);
  TQuietForm(FKeys).ShowQuietly;
  TQuietForm(FAct).ShowQuietly;
end;


procedure TSendKeysTests.Setup;
var
  F: TKeysForm;
begin
  Inc(FPipeCounter);
  FPipeName := '\\.\pipe\AutopilotTestSK.' + IntToStr(GetCurrentProcessId) + '.' + IntToStr(FPipeCounter);

  F := TKeysForm(FKeys);
  F.EdtKeys.Text    := '';
  F.LastKey         := 0;
  F.LastShift       := [];
  F.KeyDownCount    := 0;
  F.KeyPressCount   := 0;
  F.OkClicks        := 0;
  F.CancelClicks    := 0;
  TKeysActionForm(FAct).SaveRuns := 0;
  TKeysActionForm(FAct).GrdCells.EditorMode := FALSE;
  TKeysActionForm(FAct).GrdCells.Col        := 0;
  TKeysActionForm(FAct).GrdCells.Row        := 0;
  TKeysActionForm(FAct).GrdCells.Cells[0, 0] := '';

  StartBridgeOnPipe(FPipeName);
end;


procedure TSendKeysTests.TearDown;
begin
  StopBridge;
end;


procedure TSendKeysTests.TearDownFixture;
begin
  FreeAndNil(FAct);
  FreeAndNil(FKeys);
end;


procedure TSendKeysTests.Test_SendKeys_CtrlS_OnKeyDownGetsKeyAndShift;
var
  F: TKeysForm;
begin
  F := TKeysForm(FKeys);
  Assert.AreEqual('KeysForm.edtKeys', SendKeysOk(FPipeName, 'KeysForm.edtKeys', 'Ctrl+S', ''), 'target');
  Assert.AreEqual(Integer(Ord('S')), Integer(F.LastKey), 'OnKeyDown key');
  Assert.IsTrue(F.LastShift * [ssCtrl, ssShift, ssAlt] = [ssCtrl], 'OnKeyDown Shift must be exactly [ssCtrl]; ssShift=' +
                BoolToStr(ssShift in F.LastShift, TRUE) + ' ssAlt=' + BoolToStr(ssAlt in F.LastShift, TRUE) + ' ssCtrl=' + BoolToStr(ssCtrl in F.LastShift, TRUE));
end;


procedure TSendKeysTests.Test_SendKeys_TextTypesIntoEditOneKeyPressPerChar;
var
  F: TKeysForm;
begin
  F := TKeysForm(FKeys);
  SendKeysOk(FPipeName, 'KeysForm.edtKeys', '', 'aB3 x');
  Assert.AreEqual('aB3 x', F.EdtKeys.Text, 'typed text');
  Assert.AreEqual(5, F.KeyPressCount, 'one OnKeyPress per character');
  Assert.AreEqual(5, F.KeyDownCount, 'one OnKeyDown per character');
end;


procedure TSendKeysTests.Test_SendKeys_ActionShortCutRunsOnExecute;
begin
  SendKeysOk(FPipeName, 'KeysActionForm.edtAct', 'ctrl+s', '');
  Assert.AreEqual(1, TKeysActionForm(FAct).SaveRuns, 'Ctrl+S must run the action');
  Assert.AreEqual('', TKeysActionForm(FAct).EdtAct.Text, 'the shortcut must not type into the edit');
end;


procedure TSendKeysTests.Test_SendKeys_EnterClicksDefaultButton;
var
  F: TKeysForm;
begin
  F := TKeysForm(FKeys);
  SendKeysOk(FPipeName, 'KeysForm.edtKeys', 'Enter', 'hi');
  Assert.AreEqual(1, F.OkClicks, 'Enter must click the Default button');
  Assert.AreEqual(0, F.CancelClicks, 'Enter must not click the Cancel button');
  Assert.AreEqual('hi', F.EdtKeys.Text, 'text is typed before the keys');
end;


{ The demo app case: a button had the focus while the form was active, then the form was deactivated. That button still acts as the default (TCustomButton.CMFocusChanged), so without a focus-change notice Enter on the edit clicked it. }
procedure TSendKeysTests.Test_SendKeys_EnterAfterAnotherButtonHadFocus;
var
  F: TKeysForm;
begin
  F := TKeysForm(FKeys);
  F.Perform(CM_FOCUSCHANGED, 0, LPARAM(F.BtnCancel));
  SendKeysOk(FPipeName, 'KeysForm.edtKeys', 'Enter', '');
  Assert.AreEqual(0, F.CancelClicks, 'Enter clicked the button that had the focus earlier');
  Assert.AreEqual(1, F.OkClicks, 'Enter must click the Default button');
end;


procedure TSendKeysTests.Test_SendKeys_EscapeClicksCancelButton;
var
  F: TKeysForm;
begin
  F := TKeysForm(FKeys);
  SendKeysOk(FPipeName, 'KeysForm.edtKeys', 'Esc', '');
  Assert.AreEqual(1, F.CancelClicks, 'Escape must click the Cancel button');
  Assert.AreEqual(0, F.OkClicks, 'Escape must not click the Default button');
end;


procedure TSendKeysTests.Test_SendKeys_UnknownKeyNameRejectedAndNothingSent;
var
  F: TKeysForm;
  Root: TJSONObject;
begin
  F := TKeysForm(FKeys);
  Root := CallBridge(FPipeName, 'send_keys', KeysArgs('KeysForm.edtKeys', 'A Ctrl+Bogus', 'xyz'));
  try
    Assert.AreEqual(ErrInvalidRequest, GetErrorCode(Root), 'unknown key name: ' + ErrorMessageOf(Root));
    Assert.Contains(ErrorMessageOf(Root), 'Bogus', 'the message must name the bad token');
  finally
    FreeAndNil(Root);
  end;
  Assert.AreEqual('', F.EdtKeys.Text, 'nothing may be typed');
  Assert.AreEqual(0, F.KeyDownCount, 'no key may be sent');
end;


procedure TSendKeysTests.Test_SendKeys_DisabledControlRejected;
var
  Root: TJSONObject;
begin
  Root := CallBridge(FPipeName, 'send_keys', KeysArgs('KeysForm.edtOff', 'A', ''));
  try
    Assert.AreEqual(ErrControlDisabled, GetErrorCode(Root), 'disabled: ' + ErrorMessageOf(Root));
  finally
    FreeAndNil(Root);
  end;
  Assert.AreEqual('', TKeysForm(FKeys).EdtOff.Text, 'a disabled edit must stay empty');
end;


procedure TSendKeysTests.Test_SendKeys_LabelCannotTakeFocus;
var
  Root: TJSONObject;
begin
  Root := CallBridge(FPipeName, 'send_keys', KeysArgs('KeysForm.lblInfo', 'A', ''));
  try
    Assert.AreEqual(ErrUnsupportedAction, GetErrorCode(Root), 'label: ' + ErrorMessageOf(Root));
  finally
    FreeAndNil(Root);
  end;
end;


procedure TSendKeysTests.Test_SendKeys_CtrlIsUpAfterTheCall;
var
  F: TKeysForm;
begin
  F := TKeysForm(FKeys);
  SendKeysOk(FPipeName, 'KeysForm.edtKeys', 'Ctrl+Shift+Z', '');
  Assert.IsTrue(F.LastShift * [ssCtrl, ssShift] = [ssCtrl, ssShift], 'the chord must reach OnKeyDown with Ctrl and Shift');
  Assert.AreEqual(0, Integer(GetKeyState(VK_CONTROL) and $8000), 'Ctrl must be up after send_keys');
  Assert.AreEqual(0, Integer(GetKeyState(VK_SHIFT) and $8000), 'Shift must be up after send_keys');
end;


{ An editing TStringGrid does not type a character itself: TCustomGrid.WMChar posts it to its in-place editor, a child window of the grid (ShowEditorChar, Vcl.Grids.pas).
  PeekMessage with the grid's handle also returns messages of the grid's children, so the bridge once sent that character back to the grid, which posted it again: the main thread looped for ever.
  Each character must land in the cell exactly once, and the call must return. }
procedure TSendKeysTests.Test_SendKeys_TextIntoEditingStringGridLandsInCell;
var
  Grid: TStringGrid;
begin
  Grid := TKeysActionForm(FAct).GrdCells;
  Assert.AreEqual('KeysActionForm.grdCells', SendKeysOk(FPipeName, 'KeysActionForm.grdCells', 'Enter', 'Ab-1'), 'target');
  Assert.AreEqual('Ab-1', Grid.Cells[0, 0], 'the typed text must land in the current cell, each character once');
  Assert.IsFalse(Grid.EditorMode, 'Enter must reach the grid and close the in-place editor (TCustomGrid.KeyPress, Vcl.Grids.pas)');
end;


{ Alt+F4 must close a modal VCL form, as the real key does. The form is not the active window (an app that is not the foreground app). }
procedure TSendKeysTests.Test_SendKeys_AltF4_PathOnModalForm_ClosesIt;
begin
  AssertAltF4Closed(AltF4OnModal(FPipeName, 'KeysModalForm'), 'KeysModalForm', FALSE);
end;


procedure TSendKeysTests.Test_SendKeys_AltF4_PathOnEditOfModalForm_ClosesIt;
begin
  AssertAltF4Closed(AltF4OnModal(FPipeName, 'KeysModalForm.edtModal'), 'KeysModalForm.edtModal', FALSE);
end;


{ With no path the keys go where a real key press would go. While a modal form is open that is the modal form: every other form is disabled. }
procedure TSendKeysTests.Test_SendKeys_AltF4_NoPath_GoesToTheModalForm;
begin
  AssertAltF4Closed(AltF4OnModal(FPipeName, ''), 'KeysModalForm', TRUE);
end;


{ click mode=message on a button of a MINIMIZED form (a customer's app, or the E2E demo started with SW_SHOWMINNOACTIVE): the click must run once the queue is pumped. }
procedure TSendKeysTests.Test_Click_ModeMessageOnMinimizedForm;
var
  F: TKeysForm;
  Root: TJSONObject;
  Args: TJSONObject;
  Msg: TMsg;
  Deadline: UInt64;
begin
  F := TKeysForm(FKeys);
  ShowWindow(F.Handle, SW_SHOWMINNOACTIVE);
  try
    Assert.IsTrue(IsIconic(F.Handle), 'the form must be minimized for this test');
    Args := TJSONObject.Create;
    Args.AddPair('path', 'KeysForm.btnOk');
    Args.AddPair('mode', 'message');
    Root := CallBridge(FPipeName, 'click', Args);
    try
      Assert.IsNotNull(GetOkResult(Root), 'click mode=message failed: ' + ErrorMessageOf(Root));
    finally
      FreeAndNil(Root);
    end;
    // Drain this thread's queue and the synchronize queue for a short while: the click runs after the answer.
    Deadline := GetTickCount64 + 500;
    while (F.OkClicks = 0) and (GetTickCount64 < Deadline) do
    begin
      CheckSynchronize(10);
      while PeekMessage(Msg, 0, 0, 0, PM_REMOVE) do
      begin
        TranslateMessage(Msg);
        DispatchMessage(Msg);
      end;
    end;
    Assert.AreEqual(1, F.OkClicks, 'the queued click on a minimized form must run exactly once');
  finally
    ShowWindow(F.Handle, SW_SHOWNOACTIVATE);
  end;
end;


initialization
  TDUnitX.RegisterTestFixture(TSendKeysTests);

end.
