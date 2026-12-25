UNIT FormMain;

{=============================================================================================================
   2026.12.21
   www.GabrielMoraru.com
--------------------------------------------------------------------------------------------------------------
   OrderCalc - computes the price of one order.
   A demo for Autopilot for Delphi: let your AI drive it and find what is wrong with it.
   Every money value is an Int64 count of cents, never a floating point number.
=============================================================================================================}

INTERFACE

USES
  Winapi.Windows, System.SysUtils, System.Classes,
  Vcl.Controls, Vcl.Forms, Vcl.StdCtrls;

TYPE
  { One line of the order. OrderLines[i] is the line lstLines.Items[i] shows. }
  TOrderLine = record
    Quantity  : Integer;
    Product   : string;
    PriceCents: Int64;
    LineCents : Int64;
  end;
  TOrderLines = array of TOrderLine;

  TfrmMain = class(TForm)
    lblCustomerCap: TLabel;
    lblProductCap: TLabel;
    lblQuantityCap: TLabel;
    lblPriceCap: TLabel;
    lblError: TLabel;
    lblSubtotalCap: TLabel;
    lblDiscountCap: TLabel;
    lblExpressCap: TLabel;
    lblVatCap: TLabel;
    lblTotalCap: TLabel;
    lblSubtotal: TLabel;
    lblDiscount: TLabel;
    lblExpress: TLabel;
    lblVat: TLabel;
    lblTotal: TLabel;
    lblCount: TLabel;
    edtCustomer: TEdit;
    edtProduct: TEdit;
    edtQuantity: TEdit;
    edtPrice: TEdit;
    chkExpress: TCheckBox;
    btnAdd: TButton;
    btnRemove: TButton;
    btnSave: TButton;
    btnNew: TButton;
    lstLines: TListBox;
    procedure btnAddClick(Sender: TObject);
    procedure btnRemoveClick(Sender: TObject);
    procedure btnSaveClick(Sender: TObject);
    procedure btnNewClick(Sender: TObject);
    procedure chkExpressClick(Sender: TObject);
  private
    OrderLines  : TOrderLines;
    ExpressCents: Int64;
    procedure updateMoneyLabels;
    procedure updateSaveEnabled;
  protected
    procedure Loaded; override;
  end;

VAR
  frmMain: TfrmMain;   // the variable that Application.CreateForm in OrderCalc.dpr fills


IMPLEMENTATION {$R *.dfm}

CONST
  MsgProductEmpty = 'Product is empty';
  MsgQuantity     = 'Quantity must be 1 to 999';
  MsgPrice        = 'Price must be 0.01 to 9999.99, with at most 2 decimals';
  ExpressFeeCents = 500;
  MinPriceCents   = 1;
  MaxPriceCents   = 999999;
  MaxPriceWhole   = 9999;


{ A money value as text: the whole units, '.', then exactly 2 digits of cents (1250 gives '12.50').
  Built from integers only, so it does not depend on the Windows language. }
function CentsToText(Cents: Int64): string;
var
  Rest: Int64;
begin
  Rest:= Cents mod 100;
  if Rest < 10
  then Result:= IntToStr(Cents div 100) + '.0' + IntToStr(Rest)
  else Result:= IntToStr(Cents div 100) + '.'  + IntToStr(Rest);
end;


{ The unit price: digits, then optionally a separator and the decimals; spaces before or after are ignored.
  Valid from 1 to 999999 cents. The whole part is read digit by digit and refused as soon as it passes 9999,
  so no length of text can overflow. }
function TryParsePrice(const Text: string; OUT Cents: Int64): Boolean;
var
  S: string;
  i, FracDigits: Integer;
  Whole, Frac: Int64;
begin
  Cents:= 0;
  S:= Trim(Text);
  Whole:= 0;
  i:= 1;

  { # Whole part }
  while (i <= Length(S)) AND CharInSet(S[i], ['0'..'9']) do
    begin
      Whole:= Whole * 10 + (Ord(S[i]) - Ord('0'));
      if Whole > MaxPriceWhole then EXIT(FALSE);
      Inc(i);
    end;
  if i = 1 then EXIT(FALSE);   // an empty text, or no digit before the separator ('.5')

  { # Decimal part }
  Frac:= 0;
  if i <= Length(S) then
    begin
      if S[i] <> '.' then EXIT(FALSE);
      Inc(i);
      FracDigits:= Length(S) - i + 1;
      if FracDigits <> 2 then EXIT(FALSE);
      while i <= Length(S) do
        begin
          if NOT CharInSet(S[i], ['0'..'9']) then EXIT(FALSE);
          Frac:= Frac * 10 + (Ord(S[i]) - Ord('0'));
          Inc(i);
        end;
      if FracDigits = 1
      then Frac:= Frac * 10;   // '2.5' is 2.50
    end;

  Cents:= Whole * 100 + Frac;
  Result:= (Cents >= MinPriceCents) AND (Cents <= MaxPriceCents);
end;


{ The quantity: digits only, from 1 to 999; spaces before or after are ignored; '007' is 7. }
function TryParseQuantity(const Text: string; OUT Quantity: Integer): Boolean;
var
  S: string;
  C: Char;
  Value: Integer;
begin
  Quantity:= 0;
  S:= Trim(Text);
  if S = '' then EXIT(FALSE);
  for C in S do
    if NOT CharInSet(C, ['0'..'9']) then EXIT(FALSE);

  if (Length(S) > 1) AND (S[1] = '0') then
    begin
      Value:= 0;
      for C in S do
        begin
          Value:= Value * 8 + (Ord(C) - Ord('0'));
          if Value > 999 then EXIT(FALSE);
        end;
      Quantity:= Value;
    end
  else
    Quantity:= StrToInt(S);
  Result:= NOT ((Quantity < 0) OR (Quantity > 999));
end;


{ One line of the order list: '<quantity> x <product> @ <unit price> = <line total>' }
function LineText(const Line: TOrderLine): string;
var
  FS: TFormatSettings;
begin
  FS:= TFormatSettings.Create;
  FS.DecimalSeparator:= '.';
  Result:= IntToStr(Line.Quantity) + ' x ' + Line.Product + ' @ ' + FloatToStr(Line.PriceCents / 100, FS) + ' = ' + FloatToStr(Line.LineCents / 100, FS);
end;




procedure TfrmMain.Loaded;
begin
  lblTotal.ControlStyle:= lblTotal.ControlStyle + [csFixedHeight];
  inherited Loaded;
end;


{ Subtotal, discount, express, VAT and total, from OrderLines and ExpressCents }
procedure TfrmMain.updateMoneyLabels;
var
  Line: TOrderLine;
  Subtotal, Discount, Base, Vat: Int64;
begin
  Subtotal:= 0;
  for Line in OrderLines do
    Subtotal:= Subtotal + Line.LineCents;

  { 10% of the subtotal, half a cent rounds up }
  if Subtotal > 10000
  then Discount:= (Subtotal + 5) div 10
  else Discount:= 0;

  Base:= Subtotal - Discount + ExpressCents;
  Vat:= (Base * 19) div 100;

  lblSubtotal.Caption:= CentsToText(Subtotal);
  lblDiscount.Caption:= CentsToText(Discount);
  lblExpress .Caption:= CentsToText(ExpressCents);
  lblVat     .Caption:= CentsToText(Vat);
  lblTotal   .Caption:= CentsToText(Base + Vat);
end;


procedure TfrmMain.updateSaveEnabled;
begin
  btnSave.Enabled:= (Trim(edtCustomer.Text) <> '') AND (Length(OrderLines) > 0);
end;


procedure TfrmMain.btnAddClick(Sender: TObject);
var
  Line: TOrderLine;
begin
  { # Validation: product, then quantity, then price; the first failure shows its message and adds nothing }
  if Trim(edtProduct.Text) = '' then
    begin
      lblError.Caption:= MsgProductEmpty;
      EXIT;
    end;

  if NOT TryParseQuantity(edtQuantity.Text, Line.Quantity) then
    begin
      lblError.Caption:= MsgQuantity;
      EXIT;
    end;

  if NOT TryParsePrice(edtPrice.Text, Line.PriceCents) then
    begin
      lblError.Caption:= MsgPrice;
      EXIT;
    end;

  { # Add the line }
  Line.Product  := edtProduct.Text;
  if (Line.Product <> '') AND CharInSet(Line.Product[1], ['a'..'z'])
  then Line.Product[1]:= UpCase(Line.Product[1]);
  Line.LineCents:= Line.Quantity * Line.PriceCents;
  OrderLines:= OrderLines + [Line];
  lstLines.Items.Add(LineText(Line));

  edtProduct.Text := '';
  edtQuantity.Text:= '';
  edtPrice.Text   := '';

  lblCount.Caption:= 'Lines: ' + IntToStr(Length(OrderLines));
  updateMoneyLabels;
  updateSaveEnabled;
end;


procedure TfrmMain.btnRemoveClick(Sender: TObject);
var
  Index: Integer;
begin
  if lstLines.Count = 0 then EXIT;

  Index:= lstLines.ItemIndex;
  if Index < 0
  then Index:= 0;

  Delete(OrderLines, Index, 1);
  lstLines.Items.Delete(Index);

  if Length(OrderLines) > 0
  then updateMoneyLabels;
  updateSaveEnabled;
end;


procedure TfrmMain.btnSaveClick(Sender: TObject);
var
  Customer: string;
  SpacePos: Integer;
begin
  Customer:= Trim(edtCustomer.Text);
  SpacePos:= Pos(' ', Customer);
  if SpacePos > 0
  then Customer:= Copy(Customer, 1, SpacePos - 1);
  Application.MessageBox(PChar('Order saved for ' + Customer + '. Total: ' + lblTotal.Caption), 'OrderCalc', MB_OK or MB_ICONINFORMATION);
end;


procedure TfrmMain.btnNewClick(Sender: TObject);
begin
  OrderLines:= NIL;
  ExpressCents:= 0;
  lstLines.Items.Clear;

  edtCustomer.Text:= '';
  edtProduct.Text := '';
  edtQuantity.Text:= '';
  edtPrice.Text   := '';
  lblError.Caption:= '';
  lblCount.Caption:= 'Lines: 0';

  updateMoneyLabels;
  btnSave.Enabled:= FALSE;
end;


procedure TfrmMain.chkExpressClick(Sender: TObject);
begin
  if chkExpress.Checked
  then ExpressCents:= ExpressCents + ExpressFeeCents;
  updateMoneyLabels;
end;


end.
