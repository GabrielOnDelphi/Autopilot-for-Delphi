UNIT Autopilot.IdeBridge.UiCommands;

{=============================================================================================================
   2026.12.16
   GabrielMoraru.com/autopilot
--------------------------------------------------------------------------------------------------------------
   Optional app commands of the IDE bridge for testing an IDE plugin: menus, editor, Error Insight, tree views.
     ide.listMenu             - the items of a main menu item, found by captions (args: path)
     ide.clickMenu            - clicks a main menu item, found by captions (args: path)
     ide.activeEditor         - the active editor: file, caret position, modified flag (args: withText)
     ide.openFile             - opens a file in the code view and moves the caret (args: fileName, line, col)
     ide.errorInsight         - the Error Insight entries of an open module (args: fileName)
     ide.codeInsightManagers  - the Code Insight managers and which of them handles .pas files
     ide.treeNodes            - the nodes of a tree view on an IDE form (args: form, index, select, maxNodes)

   Why by captions: a plugin often creates its menu items in code and leaves Name empty, and the main menu is shown by an action bar.
   The path separator is ' > ' with the blanks, because a caption may itself contain '>'.

   The unit only uses RegisterAutopilotCommand. Autopilot.IdeBridge.Register calls RegisterIdeUiCommands;
   without that call none of these commands exists, and everything else works as before.
   The finalization removes the commands, for the same reason as in Autopilot.IdeBridge.Commands.
=============================================================================================================}

INTERFACE

procedure RegisterIdeUiCommands;
procedure UnregisterIdeUiCommands;

IMPLEMENTATION

USES
  System.SysUtils, System.Classes, System.JSON, System.Math,
  Vcl.Controls, Vcl.Forms, Vcl.Menus, Vcl.ComCtrls,
  ToolsAPI,
  Autopilot.Bridge.Commands;

CONST
  CmdListMenu     = 'ide.listMenu';
  CmdClickMenu    = 'ide.clickMenu';
  CmdActiveEditor = 'ide.activeEditor';
  CmdOpenFile     = 'ide.openFile';
  CmdErrorInsight = 'ide.errorInsight';
  CmdManagers     = 'ide.codeInsightManagers';
  CmdTreeNodes    = 'ide.treeNodes';

  MenuSeparator   = ' > ';
  DefaultMaxNodes = 400;
  ReadChunk       = 16384;   // bytes per IOTAEditReader.GetText


procedure needIdeServices;
begin
  if BorlandIDEServices = NIL
  then raise EInvalidOpException.Create('The IDE services (BorlandIDEServices) are not available');
end;


function needString(AArgs: TJSONObject; const AName, ACommand: String): String;
begin
  Result := AArgs.GetValue<String>(AName, '');
  if Result = ''
  then raise EArgumentException.Create(ACommand + ' needs args.' + AName + ' (a string)');
end;


{ The main menu item at APath, a list of captions without their hotkey marks: 'Tools > Options...'. The captions match case-insensitively. }
function findMenuItem(const APath: String): TMenuItem;
var
  Part: String;
  Found: TMenuItem;
  i: Integer;
begin
  Result := (BorlandIDEServices as INTAServices).MainMenu.Items;
  for Part in APath.Split([MenuSeparator]) do
    begin
      Found := NIL;
      for i := 0 to Result.Count - 1 do
        if SameText(StripHotkey(Result.Items[i].Caption), Trim(Part)) then
          begin
            Found := Result.Items[i];
            Break;
          end;
      if Found = NIL
      then raise EArgumentException.Create('Menu item not found: ' + Trim(Part) + ' (in the path ' + APath + ')');
      Result := Found;
    end;
end;


function activeView: IOTAEditView;
begin
  Result := (BorlandIDEServices as IOTAEditorServices).TopView;
end;


{ The whole text of the buffer. The reader returns UTF-8, so the bytes are collected first and decoded once. }
function bufferText(const AView: IOTAEditView): String;
var
  Reader: IOTAEditReader;
  Chunk, All: TBytes;
  Count: Integer;
begin
  Reader := AView.Buffer.CreateReader;
  All := NIL;
  repeat
    SetLength(Chunk, ReadChunk);
    Count := Reader.GetText(Length(All), PAnsiChar(@Chunk[0]), ReadChunk);
    SetLength(Chunk, Count);
    All := All + Chunk;
  until Count < ReadChunk;
  Result := TEncoding.UTF8.GetString(All);
end;


{ file, line and col of AView; file null when no editor is open. }
function viewInfo(const AView: IOTAEditView): TJSONObject;
begin
  Result := TJSONObject.Create;
  if AView = NIL then
    begin
      Result.AddPair('file', TJSONNull.Create);
      EXIT;
    end;
  Result.AddPair('file', AView.Buffer.FileName);
  Result.AddPair('line', TJSONNumber.Create(AView.CursorPos.Line));
  Result.AddPair('col',  TJSONNumber.Create(Integer(AView.CursorPos.Col)));
end;


{ The visible form whose Name or Caption is AName. Forms that a plugin creates in code often have only a caption. }
function findForm(const AName: String): TCustomForm;
var
  i: Integer;
begin
  for i := 0 to Screen.CustomFormCount - 1 do
    begin
      Result := Screen.CustomForms[i];
      if Result.Visible and (SameText(Result.Name, AName) or SameText(Result.Caption, AName)) then EXIT;
    end;
  raise EArgumentException.Create(CmdTreeNodes + ': no visible form with the name or caption ' + AName);
end;


{ The visible tree view number AIndex (from 0) under AParent, in visual order; NIL when there are fewer. AIndex counts down on the way. }
function findTree(AParent: TWinControl; var AIndex: Integer): TCustomTreeView;
var
  i: Integer;
begin
  Result := NIL;
  for i := 0 to AParent.ControlCount - 1 do
    if AParent.Controls[i].Visible and (AParent.Controls[i] is TWinControl) then
      begin
        if AParent.Controls[i] is TCustomTreeView then
          begin
            if AIndex = 0 then EXIT(TCustomTreeView(AParent.Controls[i]));
            Dec(AIndex);
          end;
        Result := findTree(TWinControl(AParent.Controls[i]), AIndex);
        if Result <> NIL then EXIT;
      end;
end;


procedure RegisterIdeUiCommands;
begin
  RegisterAutopilotCommand(CmdListMenu,
    'The visible items of a main menu item. args: path (string, captions separated by " > ", for example View > Tool Windows). ' +
    'Returns items: caption, enabled, hasSubmenu. Some menus fill themselves only when they open.',
    function(AArgs: TJSONObject): TJSONValue
    var
      Item: TMenuItem;
      Items: TJSONArray;
      Entry, Answer: TJSONObject;
      i: Integer;
    begin
      needIdeServices;
      Item := findMenuItem(needString(AArgs, 'path', CmdListMenu));
      Answer := TJSONObject.Create;
      Items := TJSONArray.Create;
      Answer.AddPair('items', Items);   // Answer owns Items from here on
      for i := 0 to Item.Count - 1 do
        if Item.Items[i].Visible and not Item.Items[i].IsLine then
          begin
            Entry := TJSONObject.Create;
            Entry.AddPair('caption',    StripHotkey(Item.Items[i].Caption));
            Entry.AddPair('enabled',    TJSONBool.Create(Item.Items[i].Enabled));
            Entry.AddPair('hasSubmenu', TJSONBool.Create(Item.Items[i].Count > 0));
            Items.AddElement(Entry);
          end;
      Result := Answer;
    end);

  RegisterAutopilotCommand(CmdClickMenu,
    'Clicks a main menu item. args: path (string, captions separated by " > "). Returns clicked (Boolean; false when the item is disabled). ' +
    'The answer comes back before the click runs, so a modal dialog does not block the call.',
    function(AArgs: TJSONObject): TJSONValue
    var
      Item: TMenuItem;
      Path: String;
    begin
      needIdeServices;
      Path := needString(AArgs, 'path', CmdClickMenu);
      Item := findMenuItem(Path);
      if Item.Enabled
      then
        TThread.ForceQueue(NIL,
          procedure
          begin
            findMenuItem(Path).Click;   // looked up again: the item may have been freed in between
          end);
      Result := TJSONObject.Create(TJSONPair.Create('clicked', TJSONBool.Create(Item.Enabled)));
    end);

  RegisterAutopilotCommand(CmdActiveEditor,
    'The active editor. args: withText (Boolean, default false: add the whole text). ' +
    'Returns file (null when no editor is open), line, col, modified and text.',
    function(AArgs: TJSONObject): TJSONValue
    var
      View: IOTAEditView;
      Answer: TJSONObject;
    begin
      needIdeServices;
      View := activeView;
      Answer := viewInfo(View);
      if View <> NIL then
        begin
          Answer.AddPair('modified', TJSONBool.Create(View.Buffer.IsModified));
          if AArgs.GetValue<Boolean>('withText', FALSE)
          then Answer.AddPair('text', bufferText(View));
        end;
      Result := Answer;
    end);

  RegisterAutopilotCommand(CmdOpenFile,
    'Opens a file and shows its code view, also for a form unit. args: fileName (string, full path), line and col (numbers, optional: move the caret there). ' +
    'Returns file, line and col of the active editor.',
    function(AArgs: TJSONObject): TJSONValue
    var
      FileName: String;
      Module: IOTAModule;
      Source: IOTASourceEditor;
      View: IOTAEditView;
      Pos: TOTAEditPos;
      i: Integer;
    begin
      needIdeServices;
      FileName := needString(AArgs, 'fileName', CmdOpenFile);
      if not FileExists(FileName)
      then raise EFileNotFoundException.Create(CmdOpenFile + ': file not found: ' + FileName);

      (BorlandIDEServices as IOTAActionServices).OpenFile(FileName);
      Module := (BorlandIDEServices as IOTAModuleServices).FindModule(FileName);
      if Module = NIL
      then raise EInvalidOpException.Create(CmdOpenFile + ': the IDE did not open ' + FileName);
      for i := 0 to Module.ModuleFileCount - 1 do
        if Supports(Module.ModuleFileEditors[i], IOTASourceEditor, Source) then
          begin
            Source.Show;   // a form unit opens in the designer
            Break;
          end;

      View := activeView;
      if (View <> NIL) and (AArgs.GetValue<Integer>('line', 0) > 0) then
        begin
          Pos.Line := AArgs.GetValue<Integer>('line', 1);
          Pos.Col  := AArgs.GetValue<Integer>('col', 1);
          View.CursorPos := Pos;
          View.MoveViewToCursor;
          View.Paint;
        end;
      Result := viewInfo(View);
    end);

  RegisterAutopilotCommand(CmdErrorInsight,
    'The Error Insight entries of an open module. args: fileName (string, full path). Returns errors: line, col, text. ' +
    'Error Insight works in the background, so ask again when the list is still empty.',
    function(AArgs: TJSONObject): TJSONValue
    var
      FileName: String;
      ModuleErrors: IOTAModuleErrors;
      Found: TOTAErrors;
      Errors: TJSONArray;
      Entry, Answer: TJSONObject;
      i: Integer;
    begin
      needIdeServices;
      FileName := needString(AArgs, 'fileName', CmdErrorInsight);
      if not Supports((BorlandIDEServices as IOTAModuleServices).FindModule(FileName), IOTAModuleErrors, ModuleErrors)
      then raise EInvalidOpException.Create(CmdErrorInsight + ': not open, or no Error Insight for ' + FileName);
      Found := ModuleErrors.GetErrors(FileName);
      Answer := TJSONObject.Create;
      Errors := TJSONArray.Create;
      Answer.AddPair('errors', Errors);   // Answer owns Errors from here on
      for i := 0 to High(Found) do
        begin
          Entry := TJSONObject.Create;
          Entry.AddPair('line', TJSONNumber.Create(Found[i].Start.Line));
          Entry.AddPair('col',  TJSONNumber.Create(Found[i].Start.CharIndex + 1));   // CharIndex counts from 0, the col of ide.openFile from 1
          Entry.AddPair('text', Found[i].Text);
          Errors.AddElement(Entry);
        end;
      Result := Answer;
    end);

  RegisterAutopilotCommand(CmdManagers,
    'The Code Insight managers of the IDE. No args. Returns managers: name, id, enabled, handlesPas (it would serve a .pas file).',
    function(AArgs: TJSONObject): TJSONValue
    var
      Services: IOTACodeInsightServices;
      Manager: IOTACodeInsightManager;
      Managers: TJSONArray;
      Entry, Answer: TJSONObject;
      i: Integer;
    begin
      needIdeServices;
      Services := BorlandIDEServices as IOTACodeInsightServices;
      Answer := TJSONObject.Create;
      Managers := TJSONArray.Create;
      Answer.AddPair('managers', Managers);   // Answer owns Managers from here on
      for i := 0 to Services.CodeInsightManagerCount - 1 do
        begin
          Manager := Services.CodeInsightManager[i];
          Entry := TJSONObject.Create;
          Entry.AddPair('name',       Manager.Name);
          Entry.AddPair('id',         Manager.GetIDString);
          Entry.AddPair('enabled',    TJSONBool.Create(Manager.Enabled));
          Entry.AddPair('handlesPas', TJSONBool.Create(Manager.HandlesFile('Unit1.pas')));
          Managers.AddElement(Entry);
        end;
      Result := Answer;
    end);

  RegisterAutopilotCommand(CmdTreeNodes,
    'The nodes of a tree view (TCustomTreeView) on a visible form. args: form (string, the form''s Name or Caption), ' +
    'index (number, default 0: which visible tree view of the form), select (number, optional: the absolute index of a node to select), ' +
    'maxNodes (number, default 400). Returns total and nodes: index, level, text.',
    function(AArgs: TJSONObject): TJSONValue
    var
      TreeIndex, Select, i: Integer;
      Form: TCustomForm;
      Tree: TCustomTreeView;
      Nodes: TTreeNodes;
      List: TJSONArray;
      Entry, Answer: TJSONObject;
    begin
      Form := findForm(needString(AArgs, 'form', CmdTreeNodes));
      TreeIndex := AArgs.GetValue<Integer>('index', 0);
      Tree := findTree(Form, TreeIndex);
      if Tree = NIL
      then raise EArgumentException.Create(CmdTreeNodes + ': no visible tree view with this index on the form');
      Nodes := TTreeView(Tree).Items;   // Items is protected in TCustomTreeView; TTreeView only publishes it

      Select := AArgs.GetValue<Integer>('select', -1);
      if Select >= Nodes.Count
      then raise EArgumentException.Create(CmdTreeNodes + ': select is ' + IntToStr(Select) + ', but the tree has ' + IntToStr(Nodes.Count) + ' nodes');
      if Select >= 0 then
        begin
          Nodes[Select].MakeVisible;
          Nodes[Select].Selected := TRUE;
        end;

      Answer := TJSONObject.Create;
      Answer.AddPair('total', TJSONNumber.Create(Nodes.Count));
      List := TJSONArray.Create;
      Answer.AddPair('nodes', List);   // Answer owns List from here on
      for i := 0 to Min(Nodes.Count, AArgs.GetValue<Integer>('maxNodes', DefaultMaxNodes)) - 1 do
        begin
          Entry := TJSONObject.Create;
          Entry.AddPair('index', TJSONNumber.Create(i));
          Entry.AddPair('level', TJSONNumber.Create(Nodes[i].Level));
          Entry.AddPair('text',  Nodes[i].Text);
          List.AddElement(Entry);
        end;
      Result := Answer;
    end);
end;


procedure UnregisterIdeUiCommands;
begin
  UnregisterAutopilotCommand(CmdListMenu);
  UnregisterAutopilotCommand(CmdClickMenu);
  UnregisterAutopilotCommand(CmdActiveEditor);
  UnregisterAutopilotCommand(CmdOpenFile);
  UnregisterAutopilotCommand(CmdErrorInsight);
  UnregisterAutopilotCommand(CmdManagers);
  UnregisterAutopilotCommand(CmdTreeNodes);
end;


INITIALIZATION
  // empty: a FINALIZATION section needs an INITIALIZATION section

FINALIZATION
  UnregisterIdeUiCommands;



END.
