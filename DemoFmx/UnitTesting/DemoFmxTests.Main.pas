unit DemoFmxTests.Main;

{=============================================================================================================
   2026.12.17
   www.GabrielMoraru.com
--------------------------------------------------------------------------------------------------------------
   - Repeatable GUI tests of the FMX demo app on Windows (DemoFmx\Autopilot.DemoFmx.exe), with no AI: each test
     drives the running app through TAutopilotApp (Autopilot.Client) and checks what the app shows
   - The same eight tests as the VCL demo tests (DemoVCL\Push buttons\UnitTesting\), with the FMX names and texts. One test
     works differently: the modal dialog (ModalDialogIsDismissed)
   - Four more, FMX only: list_tree x, y must answer the control drawn at that pixel inside a scrolled scroll box,
     on a list box item and on an empty tab page (the ListTreeAt* tests)
   - One app for the whole fixture: [SetupFixture] starts it, [TearDownFixture] closes it
   - Three labels of the demo count up (lblCounter, lblActionResult, lblDelayed). A test reads such a label first
     and expects the next value, so the tests pass in any order, and also one at a time (--run)
   - Where the tests look for the app: DemoExePath
=============================================================================================================}

interface

uses
  System.Types,
  DUnitX.TestFramework,
  Autopilot.Client;

type
  [TestFixture]
  TDemoFmxTests = class
  private
    App: TAutopilotApp;
    function pathAt(X, Y: Integer): String;
    function rectOf(const ControlName: String): TRectF;
    function scrollFixture(Y: Single; OUT Box: TRectF): Single;
  public
    [SetupFixture]
    procedure StartApp;
    [TearDownFixture]
    procedure CloseApp;

    [Test] procedure NameIsEchoed;
    [Test] procedure IncrementCountsUp;
    [Test] procedure CheckBoxShowsItsState;
    [Test] procedure SpeedButtonRunsItsAction;
    [Test] procedure DelayedTextArrives;
    [Test] procedure ModalDialogIsDismissed;
    [Test] procedure WrongPathRaisesNotFound;
    [Test] procedure ScreenshotIsPng;

    [Test] procedure ListTreeAt_ButtonInScrolledBox;
    [Test] procedure ListTreeAt_BackgroundAboveScrolledBox;
    [Test] procedure ListTreeAt_ListBoxItem;
    [Test] procedure ListTreeAt_EmptyTabPage;
  end;


implementation

uses
  System.SysUtils, System.IOUtils, System.Math, System.JSON,
  System.Generics.Collections,   // TJSONArray.Items is an inline function that needs it (H2443)
  Autopilot.Bridge.Core;   // the error codes: ErrNotFound, ErrMainThreadBlocked

const
  FormName = 'frmFmxMain';


{ The demo app: the EXE that the environment variable AUTOPILOT_DEMOFMX_EXE names, or else Autopilot.DemoFmx.exe in
  the folder above this test EXE (DemoFmx\, where Autopilot.DemoFmx.dproj writes its Win32 EXE).
  An environment variable, not a command-line switch: DUnitX stops with an error at a switch it does not know. }
function DemoExePath: String;
begin
  Result := GetEnvironmentVariable('AUTOPILOT_DEMOFMX_EXE');
  if Result = '' then
    Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\Autopilot.DemoFmx.exe');
end;


{ The run count that a counting label of the demo shows: 0 for '-' (never ran), 3 for '3', for
  'Action ran 3 times, sender TAction' and for 'Delayed done 3' }
function RunCountIn(const LabelText: String): Integer;
var
  Digits: String;
  C: Char;
begin
  Digits := '';
  for C in LabelText do
    if CharInSet(C, ['0'..'9']) then
      Digits := Digits + C;
  if Digits = ''
  then Result := 0
  else Result := StrToInt(Digits);
end;


// The first Count bytes of a file as hex digits, e.g. '89504E47'
function FileStartHex(const FileName: String; Count: Integer): String;
var
  Bytes: TBytes;
  i: Integer;
begin
  Bytes := TFile.ReadAllBytes(FileName);
  Result := '';
  for i := 0 to Min(Count, Length(Bytes)) - 1 do
    Result := Result + IntToHex(Bytes[i], 2);
end;


function RectFromJson(AValue: TJSONValue): TRectF;
begin
  Assert.IsNotNull(AValue, 'the command answered no rectangle');
  Result := TRectF.Create(AValue.GetValue<Single>('left'),  AValue.GetValue<Single>('top'),
                          AValue.GetValue<Single>('right'), AValue.GetValue<Single>('bottom'));
end;


{ TDemoFmxTests }

{ The path of the one node that list_tree answers for the pixel X, Y of the demo form (form client coordinates) }
function TDemoFmxTests.pathAt(X, Y: Integer): String;
var
  Answer: TJSONObject;
  Items: TJSONArray;
begin
  Answer := App.Call('list_tree', TJSONObject.Create.AddPair('form', FormName).AddPair('x', TJSONNumber.Create(X)).AddPair('y', TJSONNumber.Create(Y)));
  try
    Items := Answer.GetValue('components') as TJSONArray;
    Assert.AreEqual(1, Items.Count, 'list_tree x, y must answer exactly one node');
    Result := (Items.Items[0] as TJSONObject).GetValue('path').Value;
  finally
    FreeAndNil(Answer);
  end;
end;


{ A control's AbsoluteRect (form client coordinates), from the demo command demo.absoluteRect }
function TDemoFmxTests.rectOf(const ControlName: String): TRectF;
var
  Answer: TJSONObject;
begin
  Answer := App.Call('call_method', TJSONObject.Create.AddPair('name', 'demo.absoluteRect').AddPair('args', TJSONObject.Create(TJSONPair.Create('name', ControlName))));
  try
    Result := RectFromJson(Answer.GetValue('result'));
  finally
    FreeAndNil(Answer);
  end;
end;


{ Scrolls vsbFixture to the vertical position Y (demo command demo.scrollFixture).
  Returns the position read back (the scroll box clamps it); Box: the rectangle of vsbFixture. }
function TDemoFmxTests.scrollFixture(Y: Single; OUT Box: TRectF): Single;
var
  Answer: TJSONObject;
begin
  Answer := App.Call('call_method', TJSONObject.Create.AddPair('name', 'demo.scrollFixture').AddPair('args', TJSONObject.Create(TJSONPair.Create('y', TJSONNumber.Create(Y)))));
  try
    Result := Answer.GetValue<Single>('result.viewportY');
    Box := RectFromJson(Answer.FindValue('result.box'));
  finally
    FreeAndNil(Answer);
  end;
end;


procedure TDemoFmxTests.StartApp;
begin
  { Start is the last statement here: DUnitX runs no [TearDownFixture] after a [SetupFixture] that raised.
    The app starts minimized. It ends together with this test EXE, even when the run is killed. }
  App := TAutopilotApp.Start(DemoExePath);
end;


procedure TDemoFmxTests.CloseApp;
begin
  try
    App.Close;   // WM_CLOSE, as when a user closes the app; raises, and so fails the fixture, when the app does not end
  finally
    FreeAndNil(App);
  end;
end;


procedure TDemoFmxTests.NameIsEchoed;
begin
  App.SetText('frmFmxMain.edtName', 'Gabriel');
  Assert.AreEqual('Gabriel', App.GetText('frmFmxMain.lblNameEcho'));   // edtName.OnChangeTracking copies the text into lblNameEcho
end;


procedure TDemoFmxTests.IncrementCountsUp;
var
  Before: Integer;
begin
  Before := StrToInt(App.GetText('frmFmxMain.lblCounter'));
  App.Click('frmFmxMain.btnIncrement');
  Assert.AreEqual(IntToStr(Before + 1), App.GetText('frmFmxMain.lblCounter'));
end;


procedure TDemoFmxTests.CheckBoxShowsItsState;
begin
  App.SetChecked('frmFmxMain.cbxFlag', TRUE);
  Assert.AreEqual('on', App.GetText('frmFmxMain.lblFlag'));    // cbxFlag.OnChange writes 'on' / 'off'
  App.SetChecked('frmFmxMain.cbxFlag', FALSE);
  Assert.AreEqual('off', App.GetText('frmFmxMain.lblFlag'));
end;


{ sbAction is a TSpeedButton whose Action is actFixture. The bridge clicks an action-bound FMX control through
  TControl.Click, so the action runs as for a mouse click (Sender is the action). }
procedure TDemoFmxTests.SpeedButtonRunsItsAction;
var
  Runs: Integer;
begin
  Runs := RunCountIn(App.GetText('frmFmxMain.lblActionResult'));
  App.Click('frmFmxMain.sbAction');
  Assert.AreEqual('Action ran ' + IntToStr(Runs + 1) + ' times, sender TAction', App.GetText('frmFmxMain.lblActionResult'));
end;


procedure TDemoFmxTests.DelayedTextArrives;
var
  Expected: String;
begin
  Expected := 'Delayed done ' + IntToStr(RunCountIn(App.GetText('frmFmxMain.lblDelayed')) + 1);
  App.Click('frmFmxMain.btnDelayed');                     // starts a timer that writes lblDelayed one second later
  App.WaitForText('frmFmxMain.lblDelayed', Expected);     // FALSE after 5 s; the assert below then shows what the label reads
  Assert.AreEqual(Expected, App.GetText('frmFmxMain.lblDelayed'));
end;


{ btnDialog shows a native message box (TDialogService.MessageDialog: Yes / No / Cancel), and its OnClick waits in
  the box's modal loop until the box closes. FMX has no ClickAsync (the FMX bridge answers -32005 for it), so the
  test clicks with a short timeout: the bridge gives up waiting after 500 ms and answers -32004, while the box stays
  open. Then it presses Cancel, and the box's result handler writes lblDialogResult. }
procedure TDemoFmxTests.ModalDialogIsDismissed;
const
  ClosedWithCancel = 'Dialog closed with 2';   // mrCancel = 2
var
  Code: Integer;
begin
  Code := 0;
  try
    App.Click('frmFmxMain.btnDialog', 1, 500);
  except
    on E: EAutopilotError do
      Code := E.Code;   // kept for the assert below; any other exception fails the test
  end;
  Assert.AreEqual(ErrMainThreadBlocked, Code, 'the click on btnDialog did not wait in the modal box');   // -32004
  Assert.IsTrue(App.DismissDialog('cancel'), 'the dialog of btnDialog did not close');
  App.WaitForText('frmFmxMain.lblDialogResult', ClosedWithCancel);
  Assert.AreEqual(ClosedWithCancel, App.GetText('frmFmxMain.lblDialogResult'));
end;


procedure TDemoFmxTests.WrongPathRaisesNotFound;
var
  Code: Integer;
begin
  Code := 0;
  try
    App.GetText('frmFmxMain.lblNoSuchLabel');
  except
    on E: EAutopilotError do
      Code := E.Code;   // kept for the assert below; any other exception fails the test
  end;
  Assert.AreEqual(ErrNotFound, Code);   // -32001: no control has this path
end;


procedure TDemoFmxTests.ScreenshotIsPng;
var
  FileName: String;
begin
  FileName := TPath.Combine(TPath.GetTempPath, 'Autopilot.DemoFmxTests - frmFmxMain.png');
  DeleteFile(FileName);   // a file left by an earlier run must not pass this test
  App.Screenshot('frmFmxMain', FileName);
  Assert.AreEqual('89504E470D0A1A0A', FileStartHex(FileName, 8));   // the PNG signature
end;


{ The content of an FMX scroll box keeps the size of the visible box and moves up by the scroll position, while the
  buttons in it keep their content coordinates. Scrolled by exactly the box height, every visible point of the box
  lies outside the content's own 0..Height, so a walk that tests that rectangle instead of the content's ClipRect
  answers the scroll box. The preconditions prove that the box really scrolled (the demo starts minimized). }
procedure TDemoFmxTests.ListTreeAt_ButtonInScrolledBox;
var
  Box, Dummy, Before, After: TRectF;
  N: Single;
begin
  scrollFixture(0, Box);
  Before := rectOf('btnScroll3');
  N := scrollFixture(Box.Height, Box);
  try
    After := rectOf('btnScroll3');
    Assert.AreEqual(Box.Height, N, 0.01, 'precondition: vsbFixture did not scroll by its own height');
    Assert.AreEqual(N, Before.Top - After.Top, 0.01, 'precondition: btnScroll3 did not move up by the scroll position');
    Assert.IsTrue(Box.Contains(After.CenterPoint), 'precondition: the middle of btnScroll3 is not inside the visible box');
    Assert.AreEqual(FormName + '.btnScroll3', pathAt(Trunc(After.CenterPoint.X), Trunc(After.CenterPoint.Y)));
  finally
    scrollFixture(0, Dummy);
  end;
end;


{ The same scrolled box, seen from outside: the content's own 0..Height rectangle now lies right above the box, over
  bare form background, where btnScroll2 sits in content coordinates (scrolled out of view). The point must answer
  the form, never the hidden button. }
procedure TDemoFmxTests.ListTreeAt_BackgroundAboveScrolledBox;
var
  Box, Dummy: TRectF;
  N: Single;
  X, Y: Integer;
begin
  scrollFixture(0, Box);
  X := Trunc(Box.CenterPoint.X);
  Y := Trunc(Box.Top) - 5;
  Assert.AreEqual(FormName, pathAt(X, Y), 'precondition: the point above the unscrolled box is not bare form background');
  N := scrollFixture(Box.Height, Box);
  try
    Assert.AreEqual(Box.Height, N, 0.01, 'precondition: vsbFixture did not scroll by its own height');
    Assert.AreEqual(FormName, pathAt(X, Y));
  finally
    scrollFixture(0, Dummy);
  end;
end;


{ A TListBox holds an unstored helper layer (FNoItemsContent, HitTest False) on top of its items. FMX's own hit test
  never stops on it; list_tree x, y must not stop on it either, and must answer the item. }
procedure TDemoFmxTests.ListTreeAt_ListBoxItem;
var
  Item: TRectF;
begin
  Item := rectOf('lbiSecond');
  Assert.IsTrue(rectOf('lbiFirst').Bottom <= Item.Top, 'precondition: the list box items are not laid out one below the other');
  Assert.IsTrue(Item.Bottom <= rectOf('lbiThird').Top, 'precondition: the list box items are not laid out one below the other');
  Assert.IsTrue(rectOf('lbxFixture').Contains(Item.CenterPoint), 'precondition: the middle of lbiSecond is not inside the list box');
  Assert.AreEqual(FormName + '.lbiSecond', pathAt(Trunc(Item.CenterPoint.X), Trunc(Item.CenterPoint.Y)));
end;


{ An empty tab page is the TTabItem's unstored content object (HitTest False), placed below the tab header, outside
  the TTabItem's own rectangle. A point on the page must answer the TTabItem, not the TTabControl. }
procedure TDemoFmxTests.ListTreeAt_EmptyTabPage;
var
  Tabs, Header: TRectF;
  X, Y: Integer;
begin
  Tabs   := rectOf('tabFixture');
  Header := rectOf('tbiEmpty');
  X := Trunc(Tabs.CenterPoint.X);
  Y := Trunc((Header.Bottom + Tabs.Bottom) / 2);
  Assert.IsTrue((Y > Header.Bottom) and (Y < Tabs.Bottom), 'precondition: the point is not on the page below the tab header');
  Assert.AreEqual(FormName + '.tbiEmpty', pathAt(X, Y));
end;


initialization
  TDUnitX.RegisterTestFixture(TDemoFmxTests);

end.
