unit OrderCalcTests.Main;

{=============================================================================================================
   2026.12.21
   www.GabrielMoraru.com
--------------------------------------------------------------------------------------------------------------
   The tests of OrderCalc (..\OrderCalc.exe), driven through TAutopilotApp (Autopilot.Client), with no AI.
   - Each test name starts with the number of the rule it checks (S2 to S21) in ..\Specification.md.
   - Every expected money value is computed by hand in the comment beside it.
   - One fresh OrderCalc per test ([Setup] / [TearDown]), so no test sees the state that another test left.
   - Only what a tester also has: set text, click, set checked, set or read a property, read text, layout_check,
     the message box.
   - DUnitX compares strings without case by default (fIgnoreCaseDefault in DUnitX.Assert.pas), so every string
     compare here passes ignoreCase = FALSE.
   - Where the tests look for the app: OrderCalcExePath
=============================================================================================================}

interface

uses
  System.JSON,
  DUnitX.TestFramework,
  Autopilot.Client;

type
  [TestFixture]
  TOrderCalcTests = class
  private
    App: TAutopilotApp;
    procedure addLine(const Product, Quantity, Price: string);
    function  textOf(const Control: string): string;
    function  listText: string;
    function  saveEnabled: string;
    procedure checkText(const Control, Expected: string);
    procedure checkRefused(const Product, Quantity, Price, ExpectedMsg: string);
    function  layoutCheck: TJSONObject;
    function  layoutFaults(const Control: string; OfThisControl: Boolean; OUT OldFaults: string): string;
    function  waitForDialogText(TimeoutMs: Integer): string;
  public
    [Setup]
    procedure StartApp;
    [TearDown]
    procedure CloseApp;

    [Test] procedure Rule_S2_QuantityAndPriceRanges;
    [Test] procedure Rule_S2_QuantityZeroRefused;
    [Test] procedure Rule_S2_CommaPriceAccepted;
    [Test] procedure Rule_S2_OneDecimalPriceAccepted;
    [Test] procedure Rule_S3_LineTextAndFieldsEmptied;
    [Test] procedure Rule_S3_ListMoneyTwoDecimals;
    [Test] procedure Rule_S4_ErrorMessagesInOrder;
    [Test] procedure Rule_S4_LongQuantityShowsError;
    [Test] procedure Rule_S4_SuccessfulAddEmptiesError;
    [Test] procedure Rule_S5_LineTotalIsQuantityTimesPrice;
    [Test] procedure Rule_S6_SubtotalIsSumOfLines;
    [Test] procedure Rule_S7_DiscountTenPercentFrom100;
    [Test] procedure Rule_S7_DiscountAtExactly100;
    [Test] procedure Rule_S8_ExpressCheckedOnceIs5;
    [Test] procedure Rule_S8_UncheckExpressRemovesFee;
    [Test] procedure Rule_S9_VatRoundedOnRoundedDiscount;
    [Test] procedure Rule_S9_VatRoundsHalfCentUp;
    [Test] procedure Rule_S10_TotalFormula;
    [Test] procedure Rule_S11_MoneyLabelsTwoDecimals;
    [Test] procedure Rule_S12_CountLabel;
    [Test] procedure Rule_S12_RemoveUpdatesCount;
    [Test] procedure Rule_S13_RemoveSelectedLine;
    [Test] procedure Rule_S13_RemoveWithoutSelectionDoesNothing;
    [Test] procedure Rule_S13_RemoveLastLineZeroesLabels;
    [Test] procedure Rule_S14_SaveOrderEnabledAndMessage;
    [Test] procedure Rule_S14_SaveDisabledAfterNameEmptied;
    [Test] procedure Rule_S14_SaveMessageFullCustomerName;
    [Test] procedure Rule_S15_NewOrderEmptiesEverything;
    [Test] procedure Rule_S15_NewOrderUnchecksExpress;
    [Test] procedure Rule_S16_LayoutOfOtherControls;
    [Test] procedure Rule_S16_LayoutOfTotalLabel;
    [Test] procedure Rule_S17_SameProductTwoLines;
    [Test] procedure Rule_S18_QuantityLeadingZeros;
    [Test] procedure Rule_S18_LeadingZeroQuantityIsDecimal;
    [Test] procedure Rule_S19_DiscountOnSubtotalOnly;
    [Test] procedure Rule_S20_AddWithoutCustomer;
    [Test] procedure Rule_S21_ProductAnyCharactersKeepsCase;
    [Test] procedure Rule_S21_ProductKeepsLowerCase;
  end;


implementation

uses
  System.SysUtils, System.Classes, System.Diagnostics,
  System.Generics.Collections;   // only for the inline TJSONArray.Items (H2443 without it)

const
  { The three messages of rule S4 }
  MsgProductEmpty = 'Product is empty';
  MsgQuantity     = 'Quantity must be 1 to 999';
  MsgPrice        = 'Price must be 0.01 to 9999.99, with at most 2 decimals';
  CRLF            = #13#10;   // TStrings.Text ends every line with it
  TotalLabel      = 'frmMain.lblTotal';


{ The app under test: the EXE that the environment variable ORDERCALC_EXE names, or else OrderCalc.exe in the
  folder above the folder of this test EXE (where OrderCalc.dproj builds it).
  An environment variable, not a command-line switch: DUnitX stops with an error at a switch it does not know. }
function OrderCalcExePath: string;
begin
  Result:= GetEnvironmentVariable('ORDERCALC_EXE');
  if Result = ''
  then Result:= ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\OrderCalc.exe');
end;


{ One field of a JSON object as text; fails the test when the field is missing }
function JsonText(Obj: TJSONObject; const Name: string): string;
var
  Value: TJSONValue;
begin
  Value:= Obj.GetValue(Name);
  Assert.IsNotNull(Value, 'the answer has no field ' + Name + ': ' + Obj.ToJSON);
  Result:= Value.Value;
end;




{ TOrderCalcTests }

procedure TOrderCalcTests.StartApp;
begin
  { Start is the last statement: the app starts minimized and ends together with this test EXE }
  App:= TAutopilotApp.Start(OrderCalcExePath);
end;


procedure TOrderCalcTests.CloseApp;
begin
  { App is NIL only when Start raised in StartApp; DUnitX has then already reported that error }
  if App = NIL then EXIT;
  try
    App.Close;   // WM_CLOSE, as when a user closes the app; raises, and so fails the test, when the app does not end
  finally
    FreeAndNil(App);
  end;
end;


procedure TOrderCalcTests.addLine(const Product, Quantity, Price: string);
begin
  App.SetText('frmMain.edtProduct',  Product);
  App.SetText('frmMain.edtQuantity', Quantity);
  App.SetText('frmMain.edtPrice',    Price);
  App.Click('frmMain.btnAdd');
end;


function TOrderCalcTests.textOf(const Control: string): string;
begin
  Result:= App.GetText('frmMain.' + Control);
end;


{ The order list, one line per order line, each ending with CRLF; '' for an empty list }
function TOrderCalcTests.listText: string;
begin
  Result:= App.ReadProperty('frmMain.lstLines', 'Items.Text');
end;


{ 'true' or 'false' }
function TOrderCalcTests.saveEnabled: string;
begin
  Result:= App.ReadProperty('frmMain.btnSave', 'Enabled');
end;


procedure TOrderCalcTests.checkText(const Control, Expected: string);
begin
  Assert.AreEqual(Expected, textOf(Control), FALSE, Control);
end;


{ "Add line" with these fields must show ExpectedMsg and add no line.
  First a failed add with ANOTHER message, so the check sees the message of this add, not one left from before. }
procedure TOrderCalcTests.checkRefused(const Product, Quantity, Price, ExpectedMsg: string);
var
  CountBefore, What: string;
begin
  What:= 'product "' + Product + '", quantity "' + Quantity + '", price "' + Price + '"';
  CountBefore:= textOf('lblCount');

  if ExpectedMsg = MsgPrice
  then addLine('', '1', '1.11')          // "Product is empty"
  else addLine('Reset', '1', 'x');       // the price message
  Assert.AreNotEqual(ExpectedMsg, textOf('lblError'), FALSE, 'the error label before ' + What);

  addLine(Product, Quantity, Price);
  Assert.AreEqual(ExpectedMsg, textOf('lblError'), FALSE, 'the error message for ' + What);
  Assert.AreEqual(CountBefore, textOf('lblCount'), FALSE, 'a line was added for ' + What);
end;


{ layout_check on frmMain with no ppi: the check at 96, then at 144 and 192 PPI. The caller frees the result. }
function TOrderCalcTests.layoutCheck: TJSONObject;
var
  Args: TJSONObject;
begin
  Args:= TJSONObject.Create;
  Args.AddPair('form', 'frmMain');
  Result:= App.Call('layout_check', Args);   // Call frees Args
end;


{ The new faults (above 96 PPI) that layout_check reports, one per line: '<ppi> <kind> <control>: <detail>'.
  OfThisControl TRUE: only the faults of Control; FALSE: only the faults of every other control.
  OldFaults: the count of faults already present at 96 PPI, as text. }
function TOrderCalcTests.layoutFaults(const Control: string; OfThisControl: Boolean; OUT OldFaults: string): string;
var
  Answer, FormNode, Fault: TJSONObject;
  Forms, Faults: TJSONArray;
  Item: TJSONValue;
begin
  Result:= '';
  Answer:= layoutCheck;
  try
    Forms:= Answer.GetValue('forms') as TJSONArray;
    Assert.IsNotNull(Forms, 'layout_check answered no forms: ' + Answer.ToJSON);
    Assert.AreEqual(1, Forms.Count, 'layout_check forms: ' + Answer.ToJSON);
    FormNode:= Forms.Items[0] as TJSONObject;
    Assert.AreEqual('frmMain', JsonText(FormNode, 'form'), FALSE, 'layout_check form');
    OldFaults:= JsonText(FormNode, 'oldFaults');

    Faults:= FormNode.GetValue('faults') as TJSONArray;
    Assert.IsNotNull(Faults, 'layout_check answered no faults list: ' + Answer.ToJSON);
    for Item in Faults do
      begin
        Fault:= Item as TJSONObject;
        if SameText(JsonText(Fault, 'control'), Control) = OfThisControl
        then Result:= Result + JsonText(Fault, 'ppi') + ' ' + JsonText(Fault, 'kind') + ' ' + JsonText(Fault, 'control') + ': ' + JsonText(Fault, 'detail') + CRLF;
      end;
  finally
    FreeAndNil(Answer);
  end;
end;


{ The text of the topmost native dialog of the app, waiting up to TimeoutMs for one to appear; '' when none did.
  dismiss_dialog with no button only lists the dialogs. }
function TOrderCalcTests.waitForDialogText(TimeoutMs: Integer): string;
var
  Answer: TJSONObject;
  Dialogs: TJSONArray;
  Watch: TStopwatch;
begin
  Result:= '';
  Watch:= TStopwatch.StartNew;
  repeat
    Answer:= App.Call('dismiss_dialog', NIL);
    try
      Dialogs:= Answer.GetValue('dialogs') as TJSONArray;
      if (Dialogs <> NIL) AND (Dialogs.Count > 0)
      then EXIT(JsonText(Dialogs.Items[0] as TJSONObject, 'text'));
    finally
      FreeAndNil(Answer);
    end;
    TThread.Sleep(50);
  until Watch.ElapsedMilliseconds > TimeoutMs;
end;




{-------------------------------------------------------------------------------------------------------------
   THE RULES S2 TO S21
-------------------------------------------------------------------------------------------------------------}

procedure TOrderCalcTests.Rule_S2_QuantityAndPriceRanges;
begin
  { # Valid: both limits of each number, spaces around them, 2 decimals, no decimal }
  addLine('Apple', ' 999 ', ' 0.01 ');   // 999 x 0.01 = 9.99
  addLine('Pear',  '1', '9999.99');      // 9999.99
  addLine('Fig',   '1', '1.10');         // 1.10 (1 decimal: Rule_S2_OneDecimalPriceAccepted)
  addLine('Kiwi',  '1', '5');            // 5.00
  checkText('lblCount', 'Lines: 4');
  checkText('lblSubtotal', '10016.08');  // 9.99 + 9999.99 + 1.10 + 5.00 = 10016.08
  Assert.AreEqual('999 x Apple @ 0.01 = 9.99' + CRLF + '1 x Pear @ 9999.99 = 9999.99' + CRLF,
                  Copy(listText, 1, Length('999 x Apple @ 0.01 = 9.99' + CRLF + '1 x Pear @ 9999.99 = 9999.99' + CRLF)), FALSE, 'the first two lines');

  { # Invalid quantities }
  checkRefused('Apple', '1000', '1.11', MsgQuantity);
  checkRefused('Apple', 'abc',  '1.11', MsgQuantity);
  checkRefused('Apple', '-1',   '1.11', MsgQuantity);
  checkRefused('Apple', '1.5',  '1.11', MsgQuantity);
  checkRefused('Apple', '1 2',  '1.11', MsgQuantity);
  checkRefused('Apple', '',     '1.11', MsgQuantity);

  { # Invalid prices }
  checkRefused('Apple', '1', '0',        MsgPrice);   // below 0.01
  checkRefused('Apple', '1', '0.00',     MsgPrice);
  checkRefused('Apple', '1', '10000',    MsgPrice);   // above 9999.99
  checkRefused('Apple', '1', '10000.00', MsgPrice);
  checkRefused('Apple', '1', '1.234',    MsgPrice);   // 3 decimals
  checkRefused('Apple', '1', '.5',       MsgPrice);   // no digit before the separator
  checkRefused('Apple', '1', '2.',       MsgPrice);   // no digit after the separator
  checkRefused('Apple', '1', '+5',       MsgPrice);
  checkRefused('Apple', '1', '1 000',    MsgPrice);
  checkRefused('Apple', '1', 'abc',      MsgPrice);
  checkRefused('Apple', '1', '',         MsgPrice);
  checkText('lblCount', 'Lines: 4');
end;


procedure TOrderCalcTests.Rule_S2_QuantityZeroRefused;
begin
  addLine('Apple', '0', '1.11');
  checkText('lblError', MsgQuantity);   // S2: the quantity is 1 to 999
  checkText('lblCount', 'Lines: 0');
end;


procedure TOrderCalcTests.Rule_S2_CommaPriceAccepted;
begin
  addLine('Apple', '2', '2,50');
  checkText('lblCount', 'Lines: 1');   // S2: "2,50" is accepted
  checkText('lblError', '');
  checkText('lblSubtotal', '5.00');    // 2 x 2.50
end;


procedure TOrderCalcTests.Rule_S2_OneDecimalPriceAccepted;
begin
  addLine('Apple', '2', '2.5');
  checkText('lblCount', 'Lines: 1');   // S2: 1 or 2 digits after the separator
  checkText('lblSubtotal', '5.00');    // 2 x 2.50
end;


procedure TOrderCalcTests.Rule_S3_LineTextAndFieldsEmptied;
begin
  checkRefused('   ', '1', '1.11', MsgProductEmpty);   // a product of only spaces counts as empty
  Assert.AreEqual('', listText, FALSE, 'the list after a product of only spaces');

  addLine('Apple', '3', '1.23');                       // 3 x 1.23 = 3.69
  Assert.AreEqual('3 x Apple @ 1.23 = 3.69' + CRLF, listText, FALSE, 'the order list');
  checkText('edtProduct',  '');
  checkText('edtQuantity', '');
  checkText('edtPrice',    '');
end;


procedure TOrderCalcTests.Rule_S3_ListMoneyTwoDecimals;
begin
  addLine('Apple', '1', '2.50');
  Assert.AreEqual('1 x Apple @ 2.50 = 2.50' + CRLF, listText, FALSE, 'the order list');   // S3: both money values at 2 decimals
end;


procedure TOrderCalcTests.Rule_S4_ErrorMessagesInOrder;
begin
  checkRefused('',      '1',   '1.11', MsgProductEmpty);
  checkRefused('   ',   'abc', 'x',    MsgProductEmpty);   // the product is checked first
  checkRefused('Apple', 'abc', 'x',    MsgQuantity);       // then the quantity
  checkRefused('Apple', '5',   'x',    MsgPrice);          // then the price
  checkText('lblCount', 'Lines: 0');
  Assert.AreEqual('', listText, FALSE, 'the order list');
end;


procedure TOrderCalcTests.Rule_S4_LongQuantityShowsError;
begin
  App.SetText('frmMain.edtProduct',  'Apple');
  App.SetText('frmMain.edtQuantity', '9999999999');
  App.SetText('frmMain.edtPrice',    '1.11');
  try
    App.Click('frmMain.btnAdd');
  except
    on E: EAutopilotError do
      Assert.Fail('"Add line" with the quantity 9999999999 raised in the app: ' + E.Message);   // a failure of the test, not an error
  end;
  checkText('lblError', MsgQuantity);   // S4
end;


procedure TOrderCalcTests.Rule_S4_SuccessfulAddEmptiesError;
begin
  addLine('', '1', '1.11');
  checkText('lblError', MsgProductEmpty);
  addLine('Apple', '1', '1.11');
  checkText('lblCount', 'Lines: 1');
  checkText('lblError', '');   // S4: a successful add empties the error label
end;


procedure TOrderCalcTests.Rule_S5_LineTotalIsQuantityTimesPrice;
begin
  addLine('Bolt', '7',  '1.11');   // 7 x 1.11 = 7.77
  addLine('Nut',  '13', '3.47');   // 13 x 3.47 = 45.11
  Assert.AreEqual('7 x Bolt @ 1.11 = 7.77' + CRLF + '13 x Nut @ 3.47 = 45.11' + CRLF, listText, FALSE, 'the order list');
end;


procedure TOrderCalcTests.Rule_S6_SubtotalIsSumOfLines;
begin
  addLine('A', '2', '1.11');   // 2.22
  checkText('lblSubtotal', '2.22');
  addLine('B', '3', '2.33');   // 6.99
  checkText('lblSubtotal', '9.21');   // 2.22 + 6.99
end;


procedure TOrderCalcTests.Rule_S7_DiscountTenPercentFrom100;
begin
  addLine('A', '1', '99.99');
  checkText('lblSubtotal', '99.99');
  checkText('lblDiscount', '0.00');    // below 100.00: no discount

  addLine('B', '1', '0.06');
  checkText('lblSubtotal', '100.05');
  checkText('lblDiscount', '10.01');   // 10% of 100.05 = 10.005, half a cent rounds up

  addLine('C', '1', '49.95');
  checkText('lblSubtotal', '150.00');
  checkText('lblDiscount', '15.00');   // 10% of 150.00
end;


procedure TOrderCalcTests.Rule_S7_DiscountAtExactly100;
begin
  addLine('A', '1', '100.00');
  checkText('lblSubtotal', '100.00');
  checkText('lblDiscount', '10.00');   // S7: 10% from 100.00 on
end;


procedure TOrderCalcTests.Rule_S8_ExpressCheckedOnceIs5;
begin
  checkText('lblExpress', '0.00');
  App.SetChecked('frmMain.chkExpress', TRUE);
  checkText('lblExpress', '5.00');
end;


procedure TOrderCalcTests.Rule_S8_UncheckExpressRemovesFee;
begin
  App.SetChecked('frmMain.chkExpress', TRUE);
  checkText('lblExpress', '5.00');
  App.SetChecked('frmMain.chkExpress', FALSE);
  checkText('lblExpress', '0.00');   // S8: 5.00 only while checked
end;


procedure TOrderCalcTests.Rule_S9_VatRoundedOnRoundedDiscount;
begin
  addLine('A', '1', '10.60');
  checkText('lblVat', '2.01');        // 19% of 10.60 = 2.014 -> 2.01

  addLine('B', '1', '89.55');         // subtotal 10.60 + 89.55 = 100.15
  checkText('lblDiscount', '10.02');  // 10% of 100.15 = 10.015 -> 10.02
  checkText('lblVat', '17.12');       // 19% of (100.15 - 10.02) = 19% of 90.13 = 17.1247 -> 17.12. With the unrounded discount: 19% of 90.135 = 17.12565 -> 17.13
end;


procedure TOrderCalcTests.Rule_S9_VatRoundsHalfCentUp;
begin
  addLine('A', '1', '10.05');
  checkText('lblVat', '1.91');   // S9: 19% of 10.05 = 1.9095 -> 1.91
end;


procedure TOrderCalcTests.Rule_S10_TotalFormula;
begin
  addLine('A', '1', '120.00');
  App.SetChecked('frmMain.chkExpress', TRUE);
  checkText('lblSubtotal', '120.00');
  checkText('lblDiscount', '12.00');   // 10% of 120.00
  checkText('lblExpress',  '5.00');
  checkText('lblVat',      '21.47');   // 19% of (120.00 - 12.00 + 5.00) = 19% of 113.00 = 21.47
  checkText('lblTotal',    '134.47');  // 120.00 - 12.00 + 5.00 + 21.47
end;


procedure TOrderCalcTests.Rule_S11_MoneyLabelsTwoDecimals;
begin
  checkText('lblSubtotal', '0.00');
  checkText('lblDiscount', '0.00');
  checkText('lblExpress',  '0.00');
  checkText('lblVat',      '0.00');
  checkText('lblTotal',    '0.00');

  addLine('A', '2', '5');              // 2 x 5.00 = 10.00
  checkText('lblSubtotal', '10.00');
  checkText('lblDiscount', '0.00');
  checkText('lblExpress',  '0.00');
  checkText('lblVat',      '1.90');    // 19% of 10.00
  checkText('lblTotal',    '11.90');   // 10.00 + 1.90
end;


procedure TOrderCalcTests.Rule_S12_CountLabel;
begin
  checkText('lblCount', 'Lines: 0');
  addLine('A', '1', '1.11');
  checkText('lblCount', 'Lines: 1');
  addLine('B', '1', '2.22');
  checkText('lblCount', 'Lines: 2');
end;


procedure TOrderCalcTests.Rule_S12_RemoveUpdatesCount;
begin
  addLine('A', '1', '1.11');
  addLine('B', '1', '2.22');
  checkText('lblCount', 'Lines: 2');
  App.SetProperty('frmMain.lstLines', 'ItemIndex', '0');
  App.Click('frmMain.btnRemove');
  Assert.AreEqual('1 x B @ 2.22 = 2.22' + CRLF, listText, FALSE, 'the order list after removing A');
  checkText('lblCount', 'Lines: 1');   // S12, S13
end;


procedure TOrderCalcTests.Rule_S13_RemoveSelectedLine;
begin
  addLine('A', '1', '1.11');
  addLine('B', '1', '2.22');
  addLine('C', '1', '3.33');
  App.SetProperty('frmMain.lstLines', 'ItemIndex', '1');   // select line B
  App.Click('frmMain.btnRemove');

  Assert.AreEqual('1 x A @ 1.11 = 1.11' + CRLF + '1 x C @ 3.33 = 3.33' + CRLF, listText, FALSE, 'the order list after removing B');
  checkText('lblSubtotal', '4.44');    // 1.11 + 3.33
  checkText('lblDiscount', '0.00');
  checkText('lblExpress',  '0.00');
  checkText('lblVat',      '0.84');    // 19% of 4.44 = 0.8436 -> 0.84
  checkText('lblTotal',    '5.28');    // 4.44 + 0.84
end;


procedure TOrderCalcTests.Rule_S13_RemoveWithoutSelectionDoesNothing;
begin
  addLine('A', '1', '1.11');
  addLine('B', '1', '2.22');
  App.SetProperty('frmMain.lstLines', 'ItemIndex', '-1');   // no line selected
  App.Click('frmMain.btnRemove');
  Assert.AreEqual('1 x A @ 1.11 = 1.11' + CRLF + '1 x B @ 2.22 = 2.22' + CRLF, listText, FALSE, 'the order list after Remove with no selection');   // S13
end;


procedure TOrderCalcTests.Rule_S13_RemoveLastLineZeroesLabels;
begin
  addLine('A', '1', '1.11');
  checkText('lblSubtotal', '1.11');
  App.SetProperty('frmMain.lstLines', 'ItemIndex', '0');
  App.Click('frmMain.btnRemove');
  Assert.AreEqual('', listText, FALSE, 'the order list after removing its only line');
  checkText('lblSubtotal', '0.00');   // S13: Remove updates every label
  checkText('lblTotal',    '0.00');
end;


procedure TOrderCalcTests.Rule_S14_SaveOrderEnabledAndMessage;
var
  BoxText: string;
  Dismissed: Boolean;
begin
  Assert.AreEqual('false', saveEnabled, FALSE, '"Save order" before any line');

  App.SetText('frmMain.edtCustomer', '   ');
  addLine('Apple', '1', '1.11');
  Assert.AreEqual('false', saveEnabled, FALSE, '"Save order" with a customer name of only spaces');

  App.SetText('frmMain.edtCustomer', 'Alice');
  addLine('Pear', '1', '2.22');
  Assert.AreEqual('true', saveEnabled, FALSE, '"Save order" with a customer name and two lines');

  { The click opens a modal message box: ClickAsync returns before the click runs }
  App.ClickAsync('frmMain.btnSave');
  try
    BoxText:= waitForDialogText(3000);
  finally
    Dismissed:= App.DismissDialog('OK');   // also when the wait raised: TearDown cannot close an app with an open box
  end;
  Assert.AreEqual('Order saved for Alice. Total: 3.96', BoxText, FALSE, 'the message box');   // subtotal 1.11 + 2.22 = 3.33; VAT 19% of 3.33 = 0.6327 -> 0.63; total 3.96
  Assert.IsTrue(Dismissed, 'the message box of "Save order" did not close');

  { The order stays on screen }
  Assert.AreEqual('1 x Apple @ 1.11 = 1.11' + CRLF + '1 x Pear @ 2.22 = 2.22' + CRLF, listText, FALSE, 'the order list after Save');
  checkText('lblTotal', '3.96');
  checkText('edtCustomer', 'Alice');
end;


procedure TOrderCalcTests.Rule_S14_SaveDisabledAfterNameEmptied;
begin
  App.SetText('frmMain.edtCustomer', 'Alice');
  addLine('Apple', '1', '1.11');
  Assert.AreEqual('true', saveEnabled, FALSE, '"Save order" with a customer name and a line');
  App.SetText('frmMain.edtCustomer', '');
  Assert.AreEqual('false', saveEnabled, FALSE, '"Save order" after the customer name was emptied');   // S14
end;


procedure TOrderCalcTests.Rule_S14_SaveMessageFullCustomerName;
var
  BoxText: string;
  Dismissed: Boolean;
begin
  App.SetText('frmMain.edtCustomer', 'Ana Maria');
  addLine('Apple', '1', '1.11');
  Assert.AreEqual('true', saveEnabled, FALSE, '"Save order" with a customer name and a line');

  App.ClickAsync('frmMain.btnSave');
  try
    BoxText:= waitForDialogText(3000);
  finally
    Dismissed:= App.DismissDialog('OK');
  end;
  Assert.IsTrue(Dismissed, 'the message box of "Save order" did not close');
  Assert.AreEqual('Order saved for Ana Maria. Total: 1.32', BoxText, FALSE, 'the message box');   // S14; VAT 19% of 1.11 = 0.2109 -> 0.21; total 1.32
end;


procedure TOrderCalcTests.Rule_S15_NewOrderEmptiesEverything;
begin
  { # Fill everything: a customer, a line, an error message, typed fields }
  App.SetText('frmMain.edtCustomer', 'Bob');
  addLine('Apple', '2', '1.23');                // 2.46
  addLine('', '1', '1.11');                     // "Product is empty"
  App.SetText('frmMain.edtProduct',  'Pear');   // typed, not added
  App.SetText('frmMain.edtQuantity', '4');
  App.SetText('frmMain.edtPrice',    '5.67');
  Assert.AreEqual('true', saveEnabled, FALSE, '"Save order" before New order');
  checkText('lblError', MsgProductEmpty);
  checkText('lblSubtotal', '2.46');

  { # New order }
  App.Click('frmMain.btnNew');
  checkText('edtCustomer', '');
  checkText('edtProduct',  '');
  checkText('edtQuantity', '');
  checkText('edtPrice',    '');
  Assert.AreEqual('', listText, FALSE, 'the order list');
  checkText('lblError',    '');
  checkText('lblSubtotal', '0.00');
  checkText('lblDiscount', '0.00');
  checkText('lblExpress',  '0.00');
  checkText('lblVat',      '0.00');
  checkText('lblTotal',    '0.00');
  checkText('lblCount',    'Lines: 0');
  Assert.AreEqual('false', saveEnabled, FALSE, '"Save order" after New order');
end;


procedure TOrderCalcTests.Rule_S15_NewOrderUnchecksExpress;
begin
  App.SetChecked('frmMain.chkExpress', TRUE);
  App.Click('frmMain.btnNew');
  Assert.AreEqual('false', App.ReadProperty('frmMain.chkExpress', 'Checked'), FALSE, '"Express delivery" after New order');   // S15
end;


procedure TOrderCalcTests.Rule_S16_LayoutOfOtherControls;
var
  OldFaults: string;
begin
  { lblTotal has a test of its own: Rule_S16_LayoutOfTotalLabel }
  Assert.AreEqual('', layoutFaults(TotalLabel, FALSE, OldFaults), FALSE, 'new layout faults of controls other than lblTotal');
  Assert.AreEqual('0', OldFaults, FALSE, 'layout faults at 96 PPI');
end;


procedure TOrderCalcTests.Rule_S16_LayoutOfTotalLabel;
var
  OldFaults: string;
begin
  Assert.AreEqual('', layoutFaults(TotalLabel, TRUE, OldFaults), FALSE, 'new layout faults of lblTotal');   // S16
end;


procedure TOrderCalcTests.Rule_S17_SameProductTwoLines;
begin
  addLine('Apple', '1', '1.23');
  addLine('Apple', '1', '1.23');
  Assert.AreEqual('1 x Apple @ 1.23 = 1.23' + CRLF + '1 x Apple @ 1.23 = 1.23' + CRLF, listText, FALSE, 'the order list');
  checkText('lblCount', 'Lines: 2');
  checkText('lblSubtotal', '2.46');   // 1.23 + 1.23
end;


procedure TOrderCalcTests.Rule_S18_QuantityLeadingZeros;
begin
  addLine('Pear', '007', '1.11');   // 7 x 1.11 = 7.77
  Assert.AreEqual('7 x Pear @ 1.11 = 7.77' + CRLF, listText, FALSE, 'the order list');
end;


procedure TOrderCalcTests.Rule_S18_LeadingZeroQuantityIsDecimal;
begin
  addLine('Pear', '010', '1.11');
  checkText('lblCount', 'Lines: 1');
  checkText('lblSubtotal', '11.10');   // S18: '010' is 10, so 10 x 1.11
end;


procedure TOrderCalcTests.Rule_S19_DiscountOnSubtotalOnly;
begin
  App.SetChecked('frmMain.chkExpress', TRUE);   // express before the line
  addLine('A', '1', '120.00');
  checkText('lblExpress',  '5.00');
  checkText('lblDiscount', '12.00');   // 10% of the subtotal 120.00; 10% of 125.00 (with express) would be 12.50
  checkText('lblVat',      '21.47');   // 19% of (120.00 - 12.00 + 5.00) = 19% of 113.00 = 21.47
end;


procedure TOrderCalcTests.Rule_S20_AddWithoutCustomer;
begin
  checkText('edtCustomer', '');
  addLine('Apple', '1', '1.23');
  Assert.AreEqual('1 x Apple @ 1.23 = 1.23' + CRLF, listText, FALSE, 'the order list');
  checkText('lblCount', 'Lines: 1');
  Assert.AreEqual('false', saveEnabled, FALSE, '"Save order" with no customer name');
end;


procedure TOrderCalcTests.Rule_S21_ProductAnyCharactersKeepsCase;
const
  Product = 'Big rED  apple #1 (' + #$00E9 + '&Co)';   // two spaces inside, mixed case, symbols, a letter beyond ASCII
begin
  addLine(Product, '2', '1.23');   // 2 x 1.23 = 2.46
  Assert.AreEqual('2 x ' + Product + ' @ 1.23 = 2.46' + CRLF, listText, FALSE, 'the order list');
end;


procedure TOrderCalcTests.Rule_S21_ProductKeepsLowerCase;
begin
  addLine('bolt', '1', '1.11');
  Assert.AreEqual('1 x bolt @ 1.11 = 1.11' + CRLF, listText, FALSE, 'the order list');   // S21: the product keeps its case
end;


initialization
  TDUnitX.RegisterTestFixture(TOrderCalcTests);

end.
