object frmMain: TfrmMain
  Left = 0
  Top = 0
  BorderIcons = [biSystemMenu, biMinimize]
  BorderStyle = bsSingle
  Caption = 'OrderCalc'
  ClientHeight = 490
  ClientWidth = 640
  Color = clBtnFace
  Font.Charset = DEFAULT_CHARSET
  Font.Color = clWindowText
  Font.Height = -13
  Font.Name = 'Segoe UI'
  Font.Style = []
  Position = poDesigned
  ShowHint = True
  TextHeight = 17
  object lblCustomerCap: TLabel
    Left = 16
    Top = 20
    Width = 95
    Height = 17
    Caption = 'Customer name:'
  end
  object lblProductCap: TLabel
    Left = 16
    Top = 56
    Width = 52
    Height = 17
    Caption = 'Product:'
  end
  object lblQuantityCap: TLabel
    Left = 16
    Top = 92
    Width = 58
    Height = 17
    Caption = 'Quantity:'
  end
  object lblPriceCap: TLabel
    Left = 16
    Top = 128
    Width = 65
    Height = 17
    Caption = 'Unit price:'
  end
  object lblError: TLabel
    Left = 16
    Top = 242
    Width = 608
    Height = 24
    Hint = 'The error message of "Add line"'
    AutoSize = False
    Font.Charset = DEFAULT_CHARSET
    Font.Color = clRed
    Font.Height = -13
    Font.Name = 'Segoe UI'
    Font.Style = []
    ParentFont = False
  end
  object lblSubtotalCap: TLabel
    Left = 400
    Top = 278
    Width = 55
    Height = 17
    Caption = 'Subtotal:'
  end
  object lblDiscountCap: TLabel
    Left = 400
    Top = 306
    Width = 58
    Height = 17
    Caption = 'Discount:'
  end
  object lblExpressCap: TLabel
    Left = 400
    Top = 334
    Width = 52
    Height = 17
    Caption = 'Express:'
  end
  object lblVatCap: TLabel
    Left = 400
    Top = 362
    Width = 27
    Height = 17
    Caption = 'VAT:'
  end
  object lblTotalCap: TLabel
    Left = 400
    Top = 390
    Width = 33
    Height = 17
    Caption = 'Total:'
  end
  object lblSubtotal: TLabel
    Left = 474
    Top = 278
    Width = 150
    Height = 24
    AutoSize = False
    Caption = '0.00'
  end
  object lblDiscount: TLabel
    Left = 474
    Top = 306
    Width = 150
    Height = 24
    AutoSize = False
    Caption = '0.00'
  end
  object lblExpress: TLabel
    Left = 474
    Top = 334
    Width = 150
    Height = 24
    AutoSize = False
    Caption = '0.00'
  end
  object lblVat: TLabel
    Left = 474
    Top = 362
    Width = 150
    Height = 24
    AutoSize = False
    Caption = '0.00'
  end
  object lblTotal: TLabel
    Left = 474
    Top = 390
    Width = 150
    Height = 18
    AutoSize = False
    Caption = '0.00'
    WordWrap = True
  end
  object lblCount: TLabel
    Left = 16
    Top = 456
    Width = 49
    Height = 17
    Hint = 'The number of lines in the order'
    Caption = 'Lines: 0'
  end
  object edtCustomer: TEdit
    Left = 150
    Top = 16
    Width = 300
    Height = 25
    TabOrder = 0
  end
  object edtProduct: TEdit
    Left = 150
    Top = 52
    Width = 300
    Height = 25
    TabOrder = 1
  end
  object edtQuantity: TEdit
    Left = 150
    Top = 88
    Width = 100
    Height = 25
    TabOrder = 2
  end
  object edtPrice: TEdit
    Left = 150
    Top = 124
    Width = 100
    Height = 25
    TabOrder = 3
  end
  object chkExpress: TCheckBox
    Left = 150
    Top = 162
    Width = 180
    Height = 21
    Caption = 'Express delivery'
    TabOrder = 4
    OnClick = chkExpressClick
  end
  object btnAdd: TButton
    Left = 16
    Top = 198
    Width = 120
    Height = 30
    Caption = 'Add line'
    TabOrder = 5
    OnClick = btnAddClick
  end
  object btnRemove: TButton
    Left = 148
    Top = 198
    Width = 120
    Height = 30
    Caption = 'Remove line'
    TabOrder = 6
    OnClick = btnRemoveClick
  end
  object btnSave: TButton
    Left = 280
    Top = 198
    Width = 120
    Height = 30
    Caption = 'Save order'
    Enabled = False
    TabOrder = 7
    OnClick = btnSaveClick
  end
  object btnNew: TButton
    Left = 412
    Top = 198
    Width = 120
    Height = 30
    Caption = 'New order'
    TabOrder = 8
    OnClick = btnNewClick
  end
  object lstLines: TListBox
    Left = 16
    Top = 276
    Width = 360
    Height = 170
    Hint = 'The lines of the order'
    ItemHeight = 17
    TabOrder = 9
  end
end
