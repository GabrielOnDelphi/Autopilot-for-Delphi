unit Autopilot.Bridge.Vcl;

{=============================================================================================================
   2026.12.01
   www.GabrielMoraru.com
--------------------------------------------------------------------------------------------------------------
   Public bridge interface for VCL target projects (Windows only)
--------------------------------------------------------------------------------------------------------------
   - Paths resolve through the Owner tree first, then through the visual parent tree (re-parented controls)
   - StartBridge / StopBridge / IsBridgeRunning; real bodies only when AUTOPILOT is defined
   - Full VCL dispatcher, 14 bridge commands: list_tree, click, get_text, set_text, set_checked, set_property, read_property, screenshot, execute_action, set_keep_awake, dismiss_dialog, send_keys, call_method, layout_check.
     The MCP server's 16 tools are these 14 plus attach and wait_for, which the MCP server handles itself
   - call_method runs the app commands registered with Autopilot.Bridge.Commands (RTL only, shared with the FMX twin)
   - layout_check: checks a form's layout at 144 and 192 PPI on a 96 PPI screen (ScaleForPPI), or leaves one form scaled to a given PPI
   - list_tree: a form with a published string property AutopilotGuide gets its text as the field guide of the form's node
   - list_tree: optional filters form (one form's nodes) and formsOnly (only the form nodes), for a large app such as the Delphi IDE
   - list_tree: optional x, y with form: the control at that pixel of the form's screenshot
   - get_text: a DB grid (TDBGrid and its descendants) answers its column titles and the rows in its buffer, plus rows and currentRow
   - screenshot: a whole form, or one control cropped out of it (path), optionally scaled down (maxWidth); a minimized form keeps its labels and other controls without a window
   - TColor and TAlphaColor coercion, one-level dotted propName, parent-inheritance auto-flip (VCL-only), opt-in click mode='message' (the click runs after the answer, on every class that has a click path)
   - How Autopilot works and how to use it with an AI: the book "Delphi in All Its Glory" Part 5, "AI-Assisted Development for Delphi", chapter "We Need a Hero - Enter Autopilot for Delphi".
     https://GabrielMoraru.com/the-delphi-in-all-its-glory-book-5-ai-assisted-development-for-delphi/
=============================================================================================================}

interface

uses
  System.Classes;

{ Starts the bridge worker thread, opens the named pipe, writes the discovery file.
  Safe to call multiple times — second+ calls are no-ops.
  No-op in builds without AUTOPILOT defined. }
procedure StartBridge;

{ Stops the bridge, closes the pipe, deletes the discovery file.
  The host should call this once the message loop has ended (e.g. right after Application.Run returns).
  If the host forgot, the unit's finalization calls it, so the worker is never leaked.
  No Application.OnDestroy hook is installed.
  No-op in builds without AUTOPILOT defined. }
procedure StopBridge;

{ TRUE when the bridge is running.
  Always FALSE when AUTOPILOT is not defined. }
function  IsBridgeRunning: Boolean;

{ For tests: start on a caller-supplied pipe name instead of the auto-computed one.
  Used by the DUnitX suite to avoid PID collisions and to find the pipe deterministically. }
procedure StartBridgeOnPipe(const APipeName: String);


implementation

{$IFDEF AUTOPILOT}
uses
  Winapi.Windows, Winapi.Messages,
  System.SysUtils, System.SyncObjs, System.JSON, System.Rtti, System.TypInfo, System.Types,
  System.NetEncoding, System.UITypes, System.UIConsts,
  System.Generics.Collections,   // inlines TJSONArray.Count/Items
  Vcl.Forms, Vcl.Controls, Vcl.StdCtrls, Vcl.ExtCtrls, Vcl.Graphics, Vcl.Imaging.PngImage, Vcl.Menus, Vcl.CheckLst, Vcl.ComCtrls,
  Autopilot.Bridge.Core, Autopilot.Bridge.Log, Autopilot.Bridge.NamedPipe, Autopilot.Bridge.NativeDialogs, Autopilot.Bridge.Worker, Autopilot.Bridge.Commands;
{$ELSE}
uses
  System.SysUtils;
{$ENDIF}


{$IFDEF AUTOPILOT}

var
  GWorker: TBridgeWorker = NIL;
  GLock  : TCriticalSection = NIL;


{ Component-tree walk and RTTI helpers ---------------------------------- }

type
  TWinControlClass = class(TWinControl);   // breaks protected scope for .Click
  TControlAccess   = class(TControl);      // breaks protected scope for .Click and .ActionLink

  { Tells HandleClick, HandleSetText, HandleSetChecked and HandleSetProperty that the app's own code freed the control they act on.
    Freeing raises nothing, so a try..except cannot see it.
    TComponent.Destroy calls Notification(opRemove) on every component registered through FreeNotification, before the memory is released (RemoveFreeNotifications in System.Classes.pas). }
  TFreeWatch = class(TComponent)
  private
    FWatched: TComponent;
  protected
    procedure Notification(AComponent: TComponent; Operation: TOperation); override;
  public
    Freed: Boolean;
    constructor Create(AWatched: TComponent); reintroduce;
  end;


constructor TFreeWatch.Create(AWatched: TComponent);
begin
  inherited Create(NIL);
  FWatched := AWatched;
  AWatched.FreeNotification(Self);
end;


procedure TFreeWatch.Notification(AComponent: TComponent; Operation: TOperation);
begin
  inherited;   // unlinks AComponent; RemoveFreeNotifications loops until this unlink happens
  if (Operation = opRemove) and (AComponent = FWatched)
  then Freed := TRUE;
end;


{ Synthetic ID for an unnamed component: '@TButton#5' where 5 is the component's current position in its owner's Components list.
  The index is computed live each time (TComponent.GetComponentIndex calls FOwner.FComponents.IndexOf(Self) in System.Classes.pas) and shifts down by 1 every time an earlier-indexed sibling is freed (TComponent.RemoveComponent compacts the list).
  A synthetic ID captured from list_tree at time T is reliable only if no earlier-indexed sibling of the target is freed between T and the next call.
  The ClassName check in MatchesLeaf rejects most stale IDs (different class at that slot) but cannot rule out a same-class collision.
  Returns '' if the component does have a name. }
function SyntheticIdFor(AComp: TComponent): String;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'SyntheticIdFor: VCL touched off the main thread');
  if AComp.Name <> '' then exit('');
  Result := '@' + AComp.ClassName + '#' + IntToStr(AComp.ComponentIndex);
end;


{ Match a leaf segment (real Name or synthetic '@ClassName#Index') against a component owned by AOwner.
  The index in a synthetic ID is OWNER-relative — '@TButton#0' against Form means Form.Components[0], against Frame means Frame.Components[0].
  Those are different components.
  The 2-part flat path 'Form.@TButton#0' is therefore ambiguous when multiple containers under Form each have a TButton at index 0: it will match the shallowest (the form's direct child, per FindDescendantOf's BFS preference).
  Callers wanting unambiguous resolution of a synthetic ID should use the anchored form 'Form.Container.@TButton#0'. }
function MatchesLeaf(AOwner: TComponent; AComp: TComponent; const ALeaf: String): Boolean;
var
  HashPos: Integer;
  ClassPart: String;
  IdxStr: String;
  Idx, ParseCode: Integer;
begin
  Result := FALSE;
  if ALeaf = '' then exit;
  if ALeaf[1] = '@'
  then
    begin
      { Synthetic: '@ClassName#Index'.
        Anchor on the owner's slot at that index, then verify the class to detect a stale ID after the form was reshaped. }
      HashPos := Pos('#', ALeaf);
      if HashPos < 3 then exit;
      ClassPart := Copy(ALeaf, 2, HashPos - 2);
      IdxStr := Copy(ALeaf, HashPos + 1, MaxInt);
      Val(IdxStr, Idx, ParseCode);
      if ParseCode <> 0 then exit;
      if (Idx < 0) or (Idx >= AOwner.ComponentCount) then exit;
      if AOwner.Components[Idx] <> AComp then exit;
      Result := SameText(AComp.ClassName, ClassPart);
    end
  else Result := SameText(AComp.Name, ALeaf);
end;


// Find a direct child of AParent matching ALeaf. Does not recurse.
function FindChildOf(AParent: TComponent; const ALeaf: String): TComponent;
var
  j: Integer;
begin
  Result := NIL;
  for j := 0 to AParent.ComponentCount - 1 do
    if MatchesLeaf(AParent, AParent.Components[j], ALeaf) then exit(AParent.Components[j]);
end;


{ Recurse from AParent looking for any descendant matching ALeaf.
  Avoids cycles via AVisited.
  Prefers shallow matches: scans ALL direct children before recursing into any of them.
  This makes 2-part flat paths predictable when a name exists at both a direct-child level and inside a nested container — the shallower one wins, matching human expectation. }
function FindDescendantOf(AParent: TComponent; const ALeaf: String; AVisited: TList): TComponent;
var
  j: Integer;
  Child: TComponent;
begin
  Result := NIL;
  { Pass 1: all direct children of AParent.
    Also seeds Visited so pass 2 doesn't reprocess the same nodes. }
  for j := 0 to AParent.ComponentCount - 1 do
    begin
      Child := AParent.Components[j];
      if AVisited.IndexOf(Child) >= 0 then Continue;
      AVisited.Add(Child);
      if MatchesLeaf(AParent, Child, ALeaf) then exit(Child);
    end;
  // Pass 2: recurse into containers, in declaration order.
  for j := 0 to AParent.ComponentCount - 1 do
    begin
      Child := AParent.Components[j];
      if Child.ComponentCount > 0 then
        begin
          Result := FindDescendantOf(Child, ALeaf, AVisited);
          if Result <> NIL then exit;
        end;
    end;
end;


{ Visual-parent fallback ------------------------------------------------- }
{ The walks above follow the Owner tree (TComponent.Components).
  A control re-parented from another form or frame changes its Parent but keeps its Owner, so a path through the form where it is SHOWN finds nothing there.
  The helpers below follow the visual tree (TWinControl.Controls) instead.
  FindComponentByPath calls them only after the owner walk found nothing, so every path the owner walk resolves stays as it was. }

const
  MaxVisualDepth = 256;   // stops the recursion on a corrupt Parent chain; real forms nest far less

{ Leaf match for a control met in the visual tree.
  A synthetic '@Class#N' id is owner-relative, so it is checked against the control's own Owner. }
function MatchesVisualLeaf(AComp: TComponent; const ALeaf: String): Boolean;
begin
  if (ALeaf <> '') and (ALeaf[1] = '@')
  then Result := (AComp.Owner <> NIL) and MatchesLeaf(AComp.Owner, AComp, ALeaf)
  else Result := (ALeaf <> '') and SameText(AComp.Name, ALeaf);
end;


procedure AddUnique(AList: TList; AComp: TComponent);
begin
  if AList.IndexOf(AComp) < 0
  then AList.Add(AComp);
end;


// Adds to AMatches every control in AParent's visual subtree (Controls[], recursively) that matches ALeaf.
procedure CollectVisualDescendants(AParent: TComponent; const ALeaf: String; AMatches: TList; ADepth: Integer);
var
  j: Integer;
  Child: TControl;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'CollectVisualDescendants: VCL touched off the main thread');
  if not (AParent is TWinControl) or (ADepth > MaxVisualDepth) then exit;
  for j := 0 to TWinControl(AParent).ControlCount - 1 do
    begin
      Child := TWinControl(AParent).Controls[j];
      if MatchesVisualLeaf(Child, ALeaf)
      then AddUnique(AMatches, Child);
      CollectVisualDescendants(Child, ALeaf, AMatches, ADepth + 1);
    end;
end;


{ Anchored walk in which a child of ACur is a component ACur owns OR a control placed directly on it.
  Explores every branch, so AMatches ends up holding every component the whole path AParts[AIndex..] leads to. }
procedure CollectAnchoredMatches(ACur: TComponent; const AParts: TArray<String>; AIndex: Integer; AMatches: TList);
var
  Step: TList;
  Owned: TComponent;
  Child: TControl;
  j: Integer;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'CollectAnchoredMatches: VCL touched off the main thread');
  if AIndex > High(AParts) then
    begin
      AddUnique(AMatches, ACur);
      exit;
    end;

  Step := TList.Create;
  try
    Owned := FindChildOf(ACur, AParts[AIndex]);
    if Owned <> NIL
    then Step.Add(Owned);
    if ACur is TWinControl
    then
      for j := 0 to TWinControl(ACur).ControlCount - 1 do
        begin
          Child := TWinControl(ACur).Controls[j];
          if MatchesVisualLeaf(Child, AParts[AIndex])
          then AddUnique(Step, Child);
        end;
    for j := 0 to Step.Count - 1 do
      CollectAnchoredMatches(TComponent(Step[j]), AParts, AIndex + 1, AMatches);
  finally
    FreeAndNil(Step);
  end;
end;


{ Map a path to a TComponent.
  Returns NIL if no match.
    "Form"             — the named form itself (round-trips with list_tree's
                         emitted path for form nodes).
    "Form.Leaf"        — Leaf can be anywhere under Form (incl. inside frames).
    "*.Leaf"           — Leaf can be under any form.
    "Form.A.B.C"       — anchored walk: A is direct child of Form, B is direct
                         child of A, C is direct child of B.
  Unnamed components are addressable via '@ClassName#Index' — see SyntheticIdFor.
  The owner walk runs first.
  Only when it finds nothing, the same path is tried through the visual tree: "Form.Leaf" then means any control shown inside Form, "Form.A.B" lets each segment be owned by OR placed directly on the previous one.
  One visual match resolves the path; with two or more, Result is NIL and AMatches holds them all (the caller answers ambiguous_path). }
function FindComponentByPath(const APath: String; AMatches: TList): TComponent;
var
  i, k: Integer;
  Form: TCustomForm;
  Parts: TArray<String>;
  FormName: String;
  Cur: TComponent;
  Visited: TList;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'FindComponentByPath: VCL touched off the main thread');
  Assert(AMatches <> NIL, 'FindComponentByPath: AMatches is NIL');
  Result := NIL;
  if APath = '' then exit;

  Parts := APath.Split(['.']);
  if Length(Parts) < 1 then exit;
  FormName := Parts[0];

  for i := 0 to Screen.FormCount - 1 do
    begin
      Form := Screen.Forms[i];
      if (FormName <> '*') and not SameText(Form.Name, FormName) then Continue;

      if Length(Parts) = 1
      then
        begin
          { Path is just the form name — return the form itself.
            Wildcard '*' alone matches the first form, which is intentional (no good alternative). }
          exit(Form);
        end
      else
        if Length(Parts) = 2
        then
          begin
            // Flat search: leaf can be anywhere under the form, including inside frames.
            Visited := TList.Create;
            try
              Result := FindDescendantOf(Form, Parts[1], Visited);
            finally
              FreeAndNil(Visited);
            end;
            if Result <> NIL then exit;
          end
        else
          begin
            // Anchored walk: each segment must be a direct child of the previous.
            Cur := Form;
            for k := 1 to High(Parts) do
              begin
                Cur := FindChildOf(Cur, Parts[k]);
                if Cur = NIL then Break;
              end;
            if Cur <> NIL then exit(Cur);
          end;
    end;

  { # Visual-parent fallback }
  if Length(Parts) < 2 then exit;
  for i := 0 to Screen.FormCount - 1 do
    begin
      Form := Screen.Forms[i];
      if (FormName <> '*') and not SameText(Form.Name, FormName) then Continue;
      if Length(Parts) = 2
      then CollectVisualDescendants(Form, Parts[1], AMatches, 0)
      else CollectAnchoredMatches(Form, Parts, 1, AMatches);
    end;
  if AMatches.Count = 1
  then Result := TComponent(AMatches[0]);
end;


{ The type checks below run BEFORE a property is read or written, so that list_tree, get_text, set_text and set_checked raise no exception on a property of an unexpected type.
  A read may sit inside a try..except, but a debugger that halts on language exceptions still stops the whole app on every raise, once per such component, and the AI client then times out (-32098).
  Measured with the DPT debugger for a user's report; the Delphi IDE halts the same way when "Notify on Language Exceptions" is on.
  DevExpress bar items declare Visible as the enumeration TdxBarItemVisible.
  A property of an unexpected type is treated as missing. }

{ TRUE when TValue.AsBoolean reads AProp without raising: Boolean, ByteBool, WordBool, LongBool or an alias of them.
  System.Rtti.IsBoolType is the same test TValue's enumeration conversion (ConvEnum2Enum) makes. }
function IsReadableBooleanProp(AProp: TRttiProperty): Boolean;
begin
  Result := (AProp <> NIL) and AProp.IsReadable and (AProp.PropertyType <> NIL) and IsBoolType(AProp.PropertyType.Handle);
end;


// TRUE when TValue.AsString reads AProp without raising: a string or character type.
function IsReadableStringProp(AProp: TRttiProperty): Boolean;
begin
  Result := (AProp <> NIL) and AProp.IsReadable and (AProp.PropertyType <> NIL) and (AProp.PropertyType.TypeKind in [tkString, tkLString, tkWString, tkUString, tkChar, tkWChar]);
end;


{ TRUE when TRttiProperty.SetValue accepts AValue for AProp; AConverted is then the value to write.
  SetValue converts with TValue.Cast, which raises EInvalidCast exactly where TValue.TryCast answers FALSE (System.Rtti.pas, TRttiInstanceProperty.DoSetValue). }
function TryConvertForWrite(AProp: TRttiProperty; const AValue: TValue; OUT AConverted: TValue): Boolean;
begin
  Result := (AProp <> NIL) and (AProp.PropertyType <> NIL) and AValue.TryCast(AProp.PropertyType.Handle, AConverted);
end;


// Attempt to read a published Text/Caption-style property via RTTI.
function TryGetTextProperty(AComp: TComponent; OUT AValue: String): Boolean;
var
  Ctx: TRttiContext;
  RT: TRttiType;
  Prop: TRttiProperty;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TryGetTextProperty: VCL touched off the main thread');
  Result := FALSE;
  AValue := '';
  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(AComp.ClassType);
    if RT = NIL then exit;
    // VCL: Text first, then Caption. A Text or Caption that is not a string counts as missing.
    Prop := RT.GetProperty('Text');
    if not IsReadableStringProp(Prop)
    then Prop := RT.GetProperty('Caption');
    if not IsReadableStringProp(Prop) then exit;
    { The Caption getter on TForm can trigger handle realization in some scenarios and AV on an unrealized form.
      Swallow any read-side exception and report "no readable text" rather than crashing the dispatcher. }
    try
      AValue := Prop.GetValue(AComp).AsString;
      Result := TRUE;
    except
      BridgeLogWarn('bridge', 'TryGetTextProperty: ' + AComp.ClassName + '.' + Prop.Name + ' getter raised ' + ExceptObject.ClassName);
      Result := FALSE;
      AValue := '';
    end;
  finally
    Ctx.Free;
  end;
end;


{ Read the Hint the programmer wrote for AComp (TControl, TMenuItem, TAction, ...).
  FALSE when AComp has no string Hint or the Hint is empty. }
function TryGetHint(AComp: TComponent; OUT AValue: String): Boolean;
var
  Ctx: TRttiContext;
  RT: TRttiType;
  Prop: TRttiProperty;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TryGetHint: VCL touched off the main thread');
  Result := FALSE;
  AValue := '';
  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(AComp.ClassType);
    if RT = NIL then exit;
    Prop := RT.GetProperty('Hint');
    if not IsReadableStringProp(Prop) then exit;
    // Same guard as TryGetEnabled. Prevents leaks in HandleListTree.
    try
      AValue := Prop.GetValue(AComp).AsString;
      Result := AValue <> '';
    except
      BridgeLogWarn('bridge', 'TryGetHint: ' + AComp.ClassName + '.Hint getter raised ' + ExceptObject.ClassName);
      Result := FALSE;
      AValue := '';
    end;
  finally
    Ctx.Free;
  end;
end;


{ Reads the form's string property AutopilotGuide, the app developer's description of the form, for the guide field of list_tree.
  FALSE when the form has no such property or it is empty.
  A property of that name that is not a string is not read; it gets one WARN line in the log.
  A getter that raises is the app developer's bug: AError gets 'EClass: message' for the guideError field and a WARN line, so only this form node loses its guide, not the whole list_tree.
  Measured, do not repeat: for a fact about ONE control the guide gives no gain (7 AI runs, all right with or without it), because that control's Hint already reaches list_tree.
  The guide exists for facts about the WHOLE form: the form's own Hint cannot carry them, the end user sees it as a tooltip.
  AI agents ignore requests written in a guide and report them to the user (measured 4 of 4). }
function TryGetFormGuide(AForm: TComponent; OUT AGuide, AError: String): Boolean;
const
  GuidePropName = 'AutopilotGuide';
var
  Ctx: TRttiContext;
  RT: TRttiType;
  Prop: TRttiProperty;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TryGetFormGuide: VCL touched off the main thread');
  Result := FALSE;
  AGuide := '';
  AError := '';
  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(AForm.ClassType);
    if RT = NIL then exit;
    Prop := RT.GetProperty(GuidePropName);
    if Prop = NIL then exit;
    if not IsReadableStringProp(Prop) then
      begin
        BridgeLogWarn('bridge', 'list_tree: ' + AForm.Name + '.' + GuidePropName + ' is not a readable string property, so the form node gets no guide');
        exit;
      end;
    try
      AGuide := Prop.GetValue(AForm).AsString;
    except
      on E: Exception do
        begin
          AGuide := '';
          AError := E.ClassName + ': ' + E.Message;
          BridgeLogWarn('bridge', 'list_tree: ' + AForm.Name + '.' + GuidePropName + ' getter raised ' + AError);
          exit;
        end;
    end;
    Result := AGuide <> '';
  finally
    Ctx.Free;
  end;
end;


function TryGetEnabled(AComp: TComponent; OUT AEnabled: Boolean): Boolean;
var
  Ctx: TRttiContext;
  RT: TRttiType;
  Prop: TRttiProperty;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TryGetEnabled: VCL touched off the main thread');
  Result := FALSE;
  AEnabled := TRUE;
  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(AComp.ClassType);
    if RT = NIL then exit;
    Prop := RT.GetProperty('Enabled');
    if not IsReadableBooleanProp(Prop) then exit;   // a non-Boolean Enabled is reported as unknown
    { Same guard pattern as TryGetTextProperty: a misbehaving published getter must not propagate out and leak the in-flight TJSONArray/TJSONObject in HandleListTree.
      Swallow and report "no readable Enabled". }
    try
      AEnabled := Prop.GetValue(AComp).AsBoolean;
      Result := TRUE;
    except
      BridgeLogWarn('bridge', 'TryGetEnabled: ' + AComp.ClassName + '.Enabled getter raised ' + ExceptObject.ClassName);
      Result := FALSE;
      AEnabled := TRUE;
    end;
  finally
    Ctx.Free;
  end;
end;


function TryGetVisible(AComp: TComponent; OUT AVisible: Boolean): Boolean;
var
  Ctx: TRttiContext;
  RT: TRttiType;
  Prop: TRttiProperty;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TryGetVisible: VCL touched off the main thread');
  Result := FALSE;
  AVisible := TRUE;
  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(AComp.ClassType);
    if RT = NIL then exit;
    Prop := RT.GetProperty('Visible');
    if not IsReadableBooleanProp(Prop) then exit;   // a non-Boolean Visible (DevExpress TdxBarItemVisible) is reported as unknown
    // Same guard as TryGetEnabled. Prevents leaks in HandleListTree.
    try
      AVisible := Prop.GetValue(AComp).AsBoolean;
      Result := TRUE;
    except
      BridgeLogWarn('bridge', 'TryGetVisible: ' + AComp.ClassName + '.Visible getter raised ' + ExceptObject.ClassName);
      Result := FALSE;
      AVisible := TRUE;
    end;
  finally
    Ctx.Free;
  end;
end;


{ Data-aware controls (TDBEdit, TDBMemo, TDBCheckBox, ...) route a user edit through their TFieldDataLink: KeyPress/Toggle call DataLink.Edit (dataset enters dsEdit; TDBEdit even keeps the Windows edit read-only until then), and CMExit calls DataLink.UpdateRecord (value reaches the field buffer).
  A plain RTTI write skips both, so the dataset never leaves dsBrowse and the text is silently discarded on the next scroll.
  The helpers below replay that chain around a bridge write.

  Resolved purely via RTTI (DataField -> DataSource -> DataSet), so the bridge stays free of Data.DB and apps without a database link nothing extra. }

// Read a published property by name; FALSE when the object has no such readable property.
function TryReadProp(AObj: TObject; const AName: String; OUT AValue: TValue): Boolean;
var
  Ctx: TRttiContext;
  RT: TRttiType;
  Prop: TRttiProperty;
begin
  Result := FALSE;
  if AObj = NIL then exit;
  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(AObj.ClassType);
    if RT = NIL then exit;
    Prop := RT.GetProperty(AName);
    if (Prop = NIL) or not Prop.IsReadable then exit;
    AValue := Prop.GetValue(AObj);
    Result := TRUE;
  finally
    Ctx.Free;
  end;
end;


function HasWritableProperty(AObj: TObject; const AName: String): Boolean;
var
  Ctx: TRttiContext;
  RT: TRttiType;
  Prop: TRttiProperty;
begin
  Result := FALSE;
  if AObj = NIL then exit;
  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(AObj.ClassType);
    if RT = NIL then exit;
    Prop := RT.GetProperty(AName);
    Result := (Prop <> NIL) and Prop.IsWritable;
  finally
    Ctx.Free;
  end;
end;


{ TRUE when AComp is bound to a field: published DataField <> '' and a DataSource whose DataSet is assigned.
  AField is the TField (NIL when the dataset is closed or the name does not resolve), looked up via TDataSet.FindField so the bridge stays free of Data.DB. }
function TryResolveDataBinding(AComp: TComponent; OUT ADataSet, AField: TObject): Boolean;
var
  Ctx: TRttiContext;
  RT: TRttiType;
  M: TRttiMethod;
  V: TValue;
  FieldName: String;
  DataSource: TObject;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TryResolveDataBinding: VCL touched off the main thread');
  Result := FALSE;
  ADataSet := NIL;
  AField := NIL;
  if not TryReadProp(AComp, 'DataField', V) or (V.Kind <> tkUString) then exit;
  FieldName := V.AsString;
  if FieldName = '' then exit;
  if not TryReadProp(AComp, 'DataSource', V) or not V.IsObject then exit;
  DataSource := V.AsObject;
  if not TryReadProp(DataSource, 'DataSet', V) or not V.IsObject or (V.AsObject = NIL) then exit;
  ADataSet := V.AsObject;
  Result := TRUE;

  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(ADataSet.ClassType);
    if RT = NIL then exit;
    M := RT.GetMethod('FindField');
    if (M = NIL) or (Length(M.GetParameters) <> 1) then exit;
    V := M.Invoke(ADataSet, [FieldName]);
    if V.IsObject
    then AField := V.AsObject;
  finally
    Ctx.Free;
  end;
end;


{ Bring the dataset behind a bound control into dsEdit the way the control's own DataLink.Edit would: refuse when the control is ReadOnly, the field cannot be modified (calculated/lookup/ReadOnly), or the DataSource does not allow AutoEdit.
  A dataset that is already in dsEdit/dsInsert needs nothing (that is how an app that calls Edit itself lets the user type).
  Goes through DataSource.Edit, which honours Enabled/AutoEdit and calls DataSet.Edit.
  Returns FALSE with a message for the caller when editing is not possible. }
function TryDataBoundEdit(AComp: TComponent; ADataSet, AField: TObject; OUT AError: String): Boolean;

  function StateIsEditing: Boolean;
  var
    S: TValue;
  begin
    Result := TryReadProp(ADataSet, 'State', S) and (S.Kind = tkEnumeration) and ((S.ToString = 'dsEdit') or (S.ToString = 'dsInsert'));
  end;

var
  Ctx: TRttiContext;
  RT: TRttiType;
  M: TRttiMethod;
  V: TValue;
  DataSource: TObject;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TryDataBoundEdit: VCL touched off the main thread');
  Result := FALSE;
  AError := '';
  { A ReadOnly, CanModify or AutoEdit that is not a Boolean counts as missing: its check is skipped (IsBoolType first, so AsBoolean cannot raise). }
  if TryReadProp(AComp, 'ReadOnly', V) and IsBoolType(V.TypeInfo) and V.AsBoolean then
    begin
      AError := AComp.ClassName + '.ReadOnly is TRUE';
      exit;
    end;
  if (AField <> NIL) and TryReadProp(AField, 'CanModify', V) and IsBoolType(V.TypeInfo) and not V.AsBoolean then
    begin
      AError := 'field cannot be modified (ReadOnly, calculated or lookup field)';
      exit;
    end;
  if StateIsEditing then exit(TRUE);

  if TryReadProp(ADataSet, 'CanModify', V) and IsBoolType(V.TypeInfo) and not V.AsBoolean then
    begin
      AError := 'dataset is read-only (CanModify = FALSE)';
      exit;
    end;
  if not TryReadProp(AComp, 'DataSource', V) then exit;
  DataSource := V.AsObject;
  if TryReadProp(DataSource, 'AutoEdit', V) and IsBoolType(V.TypeInfo) and not V.AsBoolean then
    begin
      AError := 'DataSource.AutoEdit is FALSE and the dataset is not in edit mode';
      exit;
    end;

  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(DataSource.ClassType);
    if RT = NIL then exit;
    M := RT.GetMethod('Edit');
    if (M = NIL) or (Length(M.GetParameters) <> 0) then exit;
    try
      M.Invoke(DataSource, []);
    except
      on E: Exception do
        begin
          // OnBeforeEdit may Abort, a provider may refuse: report instead of a bare internal error.
          AError := 'DataSet.Edit failed: ' + E.ClassName + ': ' + E.Message;
          BridgeLogWarn('bridge', 'TryDataBoundEdit: ' + AError);
          exit;
        end;
    end;
  finally
    Ctx.Free;
  end;
  Result := StateIsEditing;
  if not Result
  then AError := 'dataset did not enter edit mode';
end;


{ Same message the VCL sends on focus loss.
  The data-aware CMExit handlers call DataLink.UpdateRecord and then run the regular OnExit chain, exactly what a user gets when tabbing away from the control. }
procedure DataBoundExit(AComp: TComponent);
begin
  Assert(GetCurrentThreadId = MainThreadID, 'DataBoundExit: VCL touched off the main thread');
  if AComp is TWinControl
  then TWinControl(AComp).Perform(CM_EXIT, 0, 0);
end;


{ Set a published string-style property via RTTI.
  Tries Text first then Caption.
  Returns FALSE if no writable matching property exists; AErrCode tells the caller whether the property is genuinely missing or simply read-only. }
function TrySetTextProperty(AComp: TComponent; const AValue: String; OUT AErrCode: Integer): Boolean;
var
  Ctx: TRttiContext;
  RT: TRttiType;
  Prop: TRttiProperty;
  NewValue, Converted: TValue;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TrySetTextProperty: VCL touched off the main thread');
  Result := FALSE;
  AErrCode := ErrRttiPropertyMissing;
  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(AComp.ClassType);
    if RT = NIL then exit;
    // A Text or Caption that cannot hold a string (an Integer Caption) counts as missing, as in TryGetTextProperty.
    NewValue := AValue;
    Prop := RT.GetProperty('Text');
    if not TryConvertForWrite(Prop, NewValue, Converted)
    then Prop := RT.GetProperty('Caption');
    if not TryConvertForWrite(Prop, NewValue, Converted) then exit;
    if not Prop.IsWritable then
      begin
        AErrCode := ErrUnsupportedAction;
        exit;
      end;
    Prop.SetValue(AComp, Converted);
    Result := TRUE;
  finally
    Ctx.Free;
  end;
end;


{ Delphi 11 color compatibility: ColorToStringExt, the csf* formats and TryStringToColor only exist from Delphi 12 (System.UIConsts).
  The three helpers below re-implement exactly the behavior the bridge used from them, so one source serves Delphi 11..13 identically. }

{ '#RRGGBB' web hex for a TColor whose top byte is zero.
  Same byte reorder as System.UIConsts.ColorToStringExt(csfWebHex): TColor stores BGR, web order is RGB.
  Only valid for top-byte-zero values — IntToHex(_, 6) emits more than 6 digits otherwise; the call site guards that. }
function ColorToWebHex(AColor: TColor): String;
var
  Hex: String;
begin
  Hex := IntToHex(Integer(AColor), 6);                                  // 'BBGGRR'
  Result := '#' + Copy(Hex, 5, 2) + Copy(Hex, 3, 2) + Copy(Hex, 1, 2); // '#RRGGBB'
end;


// '$xxxxxxxx' Pascal hex, 8 digits — same shape as ColorToStringExt(csfDelphiHex).
function ColorToDelphiHex(AColor: TColor): String;
begin
  Result := HexDisplayPrefix + IntToHex(Integer(AColor), 8);
end;


{ System.UIConsts.TryStringToColor re-implemented: cl-name via IdentToColor, then '#RRGGBB' / '#RGB' web hex, then Val ('$hex' or decimal — Val wraps '$8000000F'-style 32-bit hex into the negative range, so ColorToDelphiHex output round-trips).
  IdentToColor resolves through the RTL's own name table, so each Delphi version accepts exactly the names it can emit. }
function TryStringToColorCompat(const S: String; var AColor: TColor): Boolean;
var
  Hex6: String;
  RgbVal: Integer;
  ErrPos: Integer;
begin
  if IdentToColor(S, Integer(AColor)) then exit(TRUE);
  case Length(S) of
    7: if S[1] = '#' then Hex6 := Copy(S, 2, 6);
    4: if S[1] = '#' then Hex6 := S[2] + S[2] + S[3] + S[3] + S[4] + S[4];
  end;
  if Hex6 <> '' then
    begin
      if not TryStrToInt('$' + Hex6, RgbVal) then exit(FALSE);
      // RgbVal holds $00RRGGBB; TColor stores $00BBGGRR
      AColor := TColor(((RgbVal and $FF0000) shr 16) or (RgbVal and $00FF00) or ((RgbVal and $0000FF) shl 16));
      exit(TRUE);
    end;
  if (S <> '') and (S[1] = '#') then exit(FALSE);   // '#' with a wrong digit count
  Val(S, AColor, ErrPos);
  Result := ErrPos = 0;
end;


{ TRUE for the ByteBool / WordBool / LongBool family, INCLUDING a strong alias (`type TFlag = type WordBool`): an alias gets its own typeinfo, so a plain handle comparison misses it and the property stays unwritable.
  BaseType resolves the alias, and it is a plain record field reached through GetTypeData (System.TypInfo.pas) — present in every Delphi version, not a version-gated RTL routine of the ColorToStringExt kind.
  The RTL discriminates Boolean exactly this way in GetPropValue.
  A root enumeration's BaseType points at itself, so plain WordBool matches here too (verified by Test_SetProperty_WordBoolWritesAllBitsSet, which would fail if it did not), and Boolean answers FALSE (it keeps its own branch).
  Deliberately NOT the RTL's `MinValue < 0` shortcut (GetEnumName): a normal enumeration may legally carry a negative ordinal — the RTL declares such types itself (UCollationResult in System.Internal.ICU.pas) — and that test would misread them as booleans.
  Resolves ONE alias level, same as the RTL's own tests; an alias of an alias is not covered. }
function IsBoolFamilyType(ATypeInfo: PTypeInfo): Boolean;
var
  Base: PTypeInfo;
begin
  Result := FALSE;
  if (ATypeInfo = NIL) or (ATypeInfo^.Kind <> tkEnumeration) then exit;
  Base := GetTypeData(ATypeInfo)^.BaseType^;
  Result := (Base = TypeInfo(ByteBool)) or (Base = TypeInfo(WordBool)) or (Base = TypeInfo(LongBool));
end;


{ TAlphaColor as the AI reads it: 'claRed' for a named color, '#AARRGGBB' otherwise.
  Not AlphaColorToString: it strips the 'cla' prefix and returns 'Red' (System.UIConsts.pas, AlphaColorToString).
  AlphaColorToIdent returns the full 'claName', or 'x' + 8 hex digits for an unnamed color.
  TryParseAlphaColor accepts both forms. }
function AlphaColorToText(AColor: TAlphaColor): String;
begin
  AlphaColorToIdent(Integer(AColor), Result);
  if (Result <> '') and (Result[1] = 'x')
  then Result := '#' + Copy(Result, 2, MaxInt);
end;


{ The handler text of an event property already read into AValueRead (DescribeEventHandler in Autopilot.Bridge.Core says what it looks like).
  FALSE when AValueRead does not hold a method pointer: the type is checked before the raw read, never caught (decision "Check the RTTI type before every TValue read"). }
function TryDescribeEventValue(const AValueRead: TValue; OUT AValue, AUnit: String): Boolean;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TryDescribeEventValue: VCL touched off the main thread');
  AValue := '';
  AUnit  := '';
  if AValueRead.Kind <> tkMethod then exit(FALSE);
  if not AValueRead.IsEmpty   // IsEmpty is TRUE for a method pointer whose Code is NIL: no handler
  then AValue := DescribeEventHandler(PMethod(AValueRead.GetReferenceToRawData)^, AUnit);   // TValue.AsType<TNotifyEvent> fails on Delphi 13 (Footguns.md)
  Result := TRUE;
end;


{ Read AProp's current value off AInstance and format it as a string set_property would accept back.
  Returns FALSE on an unreadable property or a getter that throws.
  Mirrors the kinds ListWritableProperties surfaces.
  AInstance is TObject (not TComponent) so the helper also works on nested TPersistent classes reached via dotted propName.

  TAlphaColor is a `type Cardinal` (tkInteger) but we format its value as '#AARRGGBB' or the canonical 'claName' so the AI sees colors in a form it can feed back to set_property unchanged. }
function TryReadPropertyAsString(AInstance: TObject; AProp: TRttiProperty; OUT AValue: String): Boolean;
var
  V: TValue;
  EnumName: String;
  SetStr: String;
  AlphaStr: String;
  EventUnit: String;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TryReadPropertyAsString: VCL touched off the main thread');
  Result := FALSE;
  AValue := '';
  if not AProp.IsReadable then exit;
  try
    V := AProp.GetValue(AInstance);
  except
    BridgeLogWarn('bridge', 'TryReadPropertyAsString: ' + AInstance.ClassName + '.' + AProp.Name + ' getter raised ' + ExceptObject.ClassName);
    exit;
  end;
  case AProp.PropertyType.TypeKind of
    tkString, tkLString, tkWString, tkUString:
    begin
      AValue := V.AsString;
      Result := TRUE;
    end;
    tkInteger:
    begin
      { TAlphaColor short-circuit: emit '#AARRGGBB' (or 'claName' when named) instead of a raw 32-bit integer. }
      if AProp.PropertyType.Handle = TypeInfo(TAlphaColor) then
        begin
          try
            AlphaStr := AlphaColorToText(TAlphaColor(V.AsOrdinal));
            AValue := AlphaStr;
            Result := TRUE;
          except
            AValue := IntToStr(V.AsOrdinal);
            Result := TRUE;
          end;
          exit;
        end;
      { TColor: emit 'clName' for named system/standard colors, '#RRGGBB' otherwise.
        System colors (clBtnFace = $8000000F etc.) ALWAYS match ColorToIdent — they're in the registered Colors[] table — so the web-hex fallback is only reached for "plain" 24-bit BGR values where the top byte is $00.
        For top-byte-set values that miss the ident table (rare custom values), we fall back to '$00BBGGRR' Pascal-hex form, which TryParseColor accepts back via TryStringToColorCompat's Val branch.
        Reason: web hex only has 6 digits, which would silently truncate 8-digit values like $8000000F into a wrong 6-digit '#0F0000' string. }
      if AProp.PropertyType.Handle = TypeInfo(TColor) then
        begin
          try
            { ColorToIdent sets AValue to e.g. 'clRed' when the integer matches a registered TColor identifier (which includes all system colors in the $8000000x range, so the high-bit branch below is rare). }
            if not ColorToIdent(V.AsOrdinal, AValue) then
              begin
                if (V.AsOrdinal and $FF000000) = 0
                then AValue := ColorToWebHex(TColor(V.AsOrdinal))
                else
                  { Web hex's 6 digits would silently truncate 8-digit values like $8000000F into a wrong 6-digit '#0F0000' string.
                    Use Pascal-hex form for those; TryParseColor accepts both shapes back. }
                  AValue := ColorToDelphiHex(TColor(V.AsOrdinal));
              end;
            Result := TRUE;
          except
            AValue := IntToStr(V.AsOrdinal);
            Result := TRUE;
          end;
          exit;
        end;
      AValue := IntToStr(V.AsInteger);
      Result := TRUE;
    end;
    tkInt64:
    begin
      AValue := IntToStr(V.AsInt64);
      Result := TRUE;
    end;
    tkEnumeration:
      if AProp.PropertyType.Handle = TypeInfo(Boolean)
      then
        begin
          if V.AsBoolean
          then AValue := 'true'
          else AValue := 'false';
          Result := TRUE;
        end
      else
        begin
          EnumName := GetEnumName(AProp.PropertyType.Handle, V.AsOrdinal);
          if EnumName <> '' then
            begin
              AValue := EnumName;
              Result := TRUE;
            end;
        end;
    tkFloat:
    begin
      AValue := FloatToStr(V.AsExtended, FormatSettings.Invariant);
      Result := TRUE;
    end;
    tkSet:
    begin
      { SetToString emits e.g. '[biSystemMenu,biMinimize]'.
        Round-trips with StringToSet — exactly what TrySetGenericProperty's tkSet path accepts. }
      SetStr := SetToString(AProp.PropertyType.Handle, Integer(V.GetReferenceToRawData^), TRUE);
      AValue := SetStr;
      Result := TRUE;
    end;
    tkMethod:
      { An event: the handler text (not a value set_property accepts; events are read-only for the bridge).
        Only ListReadableProperties reaches this branch: ListWritableProperties skips tkMethod. }
      Result := TryDescribeEventValue(V, AValue, EventUnit);
  end;
end;


{ Build a JSON array of writable property names available on AInstance, with their RTTI type kind annotated so the AI can pick a compatible value next time.
  Each entry also carries an optional 'currentValue' string (when readable) — same shape set_property would accept back, so one round-trip sees both what can be set and what is set.
  Used by HandleSetProperty when the requested PropName is unknown.

  AInstance is TObject (not TComponent) so this also enumerates writable fields on nested TPersistent classes (e.g. TFont) reached via a dotted propName like 'Font.Size'. }
function ListWritableProperties(AInstance: TObject): TJSONArray;
var
  Ctx: TRttiContext;
  RT: TRttiType;
  Prop: TRttiProperty;
  Node: TJSONObject;
  KindName: String;
  CurStr: String;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'ListWritableProperties: VCL touched off the main thread');
  Result := TJSONArray.Create;
  try
    Ctx := TRttiContext.Create;
    try
      RT := Ctx.GetType(AInstance.ClassType);
      if RT = NIL then exit;
      for Prop in RT.GetProperties do
        begin
          if not Prop.IsWritable then Continue;
          { Only list types set_property can write today: string / int / int64 / enum / set / float / class.
            Surfacing methods, interfaces, variants etc. just sets the AI up to fail again.
            tkClass is included so the AI sees that 'Outer.Inner' nesting is available.
            TAlphaColor is tkInteger by RTTI but we label it 'alphacolor' so the AI knows to send '#AARRGGBB' / 'claName' rather than a raw integer. }
          case Prop.PropertyType.TypeKind of
            tkString, tkLString, tkWString, tkUString: KindName := 'string';
            tkInteger:
              if Prop.PropertyType.Handle = TypeInfo(TAlphaColor)
              then KindName := 'alphacolor'
              else
                if Prop.PropertyType.Handle = TypeInfo(TColor)
                then KindName := 'color'
                else KindName := 'integer';
            tkInt64:                                    KindName := 'int64';
            tkEnumeration:
              { The ByteBool/WordBool/LongBool family reads back as 'True'/'False' through GetEnumName (System.TypInfo.pas) and set_property takes it as a boolean, so tag it 'boolean' — 'enum' would send the AI hunting for enum identifiers this family does not have. }
              if (Prop.PropertyType.Handle = TypeInfo(Boolean)) or IsBoolFamilyType(Prop.PropertyType.Handle)
              then KindName := 'boolean'
              else KindName := 'enum';
            tkSet:                                      KindName := 'set';
            tkFloat:                                    KindName := 'float';
            tkClass:                                    KindName := 'class';
          else
            Continue;
          end;
          Node := TJSONObject.Create;
          try
            Node.AddPair('name', Prop.Name);
            Node.AddPair('kind', KindName);
            { For tkClass the 'currentValue' string would be a meaningless object pointer.
              Skip it for that kind — TryReadPropertyAsString already returns FALSE for tkClass, which omits the field, but be explicit. }
            if Prop.PropertyType.TypeKind <> tkClass
            then
              if TryReadPropertyAsString(AInstance, Prop, CurStr)
              then Node.AddPair('currentValue', CurStr);
            Result.AddElement(Node);   // ownership moves to Result
          except
            FreeAndNil(Node);
            raise;
          end;
        end;
    finally
      Ctx.Free;
    end;
  except
    { OOM-class guard: free the partly-built array (and its nodes) before re-raising — the caller receives only the exception, never the orphaned Result. }
    FreeAndNil(Result);
    raise;
  end;
end;


{ AI-friendly TColor parser (VCL only — FMX uses TAlphaColor).
  Accepts:
    'clRed' / 'clBtnFace' / 'cl*'  — System.UIConsts named TColor constants (case-insensitive)
    '#FF0080'                       — 6 hex digits, web RGB order.
                                      StringToColor reads R/G/B bytes into the low 3 bytes of TColor (which is BGR-stored), so the result matches what the AI meant.
    '$00800080'                     — Pascal-style hex literal ($00BBGGRR)
    '8388736'                       — decimal
    '#F08'                          — 3-digit short form (expands to '#FF0088')
  Returns FALSE without raising on anything else.
  TryStringToColorCompat already does the work — we just wrap the exception path. }
function TryParseColor(const AStrValue: String; OUT AColor: TColor): Boolean;
var
  S: String;
begin
  Result := FALSE;
  S := Trim(AStrValue);
  if S = '' then exit;
  try
    Result := TryStringToColorCompat(S, AColor);
  except
    { Defensive: TryStringToColorCompat shouldn't raise, but Val inside it could on garbage input.
      Map any escape to FALSE — caller turns this into unsupported_action. }
    Result := FALSE;
  end;
end;


{ AI-friendly TAlphaColor parser.
  Accepts:
    '#FF8000'        — 6 hex digits, alpha assumed $FF (fully opaque)
    '#80FF8000'      — 8 hex digits, full ARGB
    'claSkyBlue'     — System.UIConsts cla* constant
    'SkyBlue'        — bare name (UIConsts prepends 'cla' itself)
    '4283621118'     — decimal
    '$FF8000FF'      — Pascal-style hex literal
  Returns FALSE without raising on anything else.
  Uses StringToAlphaColor for the heavy lifting; the 6-digit short form is our own convenience layer because StringToAlphaColor treats '#FF8000' as alpha=0 (invisible) which is almost never what the AI means. }
function TryParseAlphaColor(const AStrValue: String; OUT AColor: TAlphaColor): Boolean;
var
  S: String;
begin
  Result := FALSE;
  S := Trim(AStrValue);
  if S = '' then exit;
  { 6-digit RGB short form ('#RRGGBB'): expand to 8-digit ARGB with full opacity.
    StringToAlphaColor would otherwise treat it as alpha=0 (fully transparent), which is almost never what the AI meant. }
  if (S.Length = 7) and (S[1] = '#')
  then S := '#FF' + Copy(S, 2, 6);
  try
    AColor := StringToAlphaColor(S);
    Result := TRUE;
  except
    { StrToInt64 inside StringToAlphaColor raises EConvertError on garbage.
      Swallow — the caller maps FALSE to a structured unsupported_action error. }
    Result := FALSE;
  end;
end;


{ Standard VCL has a small set of "Parent<X>: Boolean" properties whose default-TRUE state means "this control inherits <X> from its parent".
  The VCL itself auto-flips Parent<X>:=FALSE inside SetColor/FontChanged/etc. when a *value-changing* write happens (TControl.FontChanged and TControl.SetColor in Vcl.Controls.pas).
  The bridge calls this from HandleSetProperty AFTER a successful write (or elision) for two reasons:
  (a) consistency — every successful set_property leaves the control owning the property, never inheriting it, regardless of elision;
  (b) the elision path: when the live value already equals the requested value the bridge skips SetValue, so the VCL never gets a chance to do the auto-flip itself — without this helper, an elided Color resend on a freshly-created control would leave ParentColor=TRUE, making the "elided → no change" response a half-truth (Parent inheritance is still active).
  Success-only: a REJECTED value must not detach Parent<X>.
  Silent: no extra field in the response.
  List sourced from c:\Delphi\Delphi 13\source\vcl (Vcl.Controls.pas / Vcl.Forms.pas / Vcl.ComCtrls.pas). }
procedure TurnOffParentInheritFor(AInstance: TObject; const ATargetPropName: String);
const
  PAIRS: array[0..6] of record Target, Parent: String end = (
    (Target: 'Font';            Parent: 'ParentFont'),
    (Target: 'Color';           Parent: 'ParentColor'),
    (Target: 'BiDiMode';        Parent: 'ParentBiDiMode'),
    (Target: 'ShowHint';        Parent: 'ParentShowHint'),
    (Target: 'DoubleBuffered';  Parent: 'ParentDoubleBuffered'),
    (Target: 'CustomHint';      Parent: 'ParentCustomHint'),
    (Target: 'Ctl3D';           Parent: 'ParentCtl3D')
  );
var
  Ctx: TRttiContext;
  RT: TRttiType;
  ParentProp: TRttiProperty;
  Cur: TValue;
  i: Integer;
  ParentName: String;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TurnOffParentInheritFor: VCL touched off the main thread');
  ParentName := '';
  for i := Low(PAIRS) to High(PAIRS) do
    if SameText(PAIRS[i].Target, ATargetPropName) then
      begin
        ParentName := PAIRS[i].Parent;
        break;
      end;
  if ParentName = '' then exit;

  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(AInstance.ClassType);
    if RT = NIL then exit;
    ParentProp := RT.GetProperty(ParentName);
    if (ParentProp = NIL) or not ParentProp.IsWritable or not ParentProp.IsReadable then exit;
    if ParentProp.PropertyType.Handle <> TypeInfo(Boolean) then exit;
    try
      Cur := ParentProp.GetValue(AInstance);
    except
      BridgeLogWarn('bridge', 'TurnOffParentInheritFor: ' + AInstance.ClassName + '.' + ParentName + ' getter raised ' + ExceptObject.ClassName);
      exit;
    end;
    if not Cur.AsBoolean then exit;
    try
      ParentProp.SetValue(AInstance, FALSE);
    except
      { Defensive: if a custom setter raises, log it and go on - the user's actual write may still succeed, and we don't want this opportunistic helper to convert a successful set_property into an error. }
      BridgeLogWarn('bridge', 'TurnOffParentInheritFor: ' + AInstance.ClassName + '.' + ParentName + ' setter raised ' + ExceptObject.ClassName);
    end;
  finally
    Ctx.Free;
  end;
end;


{ Coerce AStrValue to a TValue of the property's declared type, then write it.
  AErrCode/AErrMsg communicate the failure mode.
  Supported types match ListWritableProperties' filter: string, integer, int64, boolean, other enum, set-of-enum, float.

  On tkEnumeration we accept BOTH the enum identifier ('poDesigned') and its ordinal ('1').
  Boolean is handled specially since RTTI exposes it as tkEnumeration with TypeInfo=Boolean.
  On tkSet we accept a bracket literal ('[a,b]'), a bare list ('a,b'), the empty set ('[]'), or a numeric ordinal.
  Returns FALSE without raising — bridge worker translates the out parameters into a structured error response.

  Dotted propName ('Font.Size', 'Lines.Text'): when the outer property is tkClass and APropName contains exactly one dot, we recurse onto the inner object with the inner property name.
  Only one level of nesting is supported.
  The inner object must be non-nil and an actual instance — failure modes are surfaced as unsupported_action / rtti_property_missing the same way as the flat path.

  TAlphaColor (RTTI says tkInteger) is detected by type handle and routed through TryParseAlphaColor so the AI can pass '#FF8000' or 'claSkyBlue' instead of a raw 32-bit integer.

  AInstance is TObject (not TComponent) — the recursive call passes the inner TPersistent (e.g. TFont, TStrings) which is not a TComponent.

  AFailedInstance: on FALSE return with ErrRttiPropertyMissing, this is set to the object the lookup was performed against — the OUTER component on a flat failure, or the INNER class instance when a dotted propName's inner was the typo.
  HandleSetProperty uses this to populate availableProperties with the correct class's writable surface.

  AElided: on TRUE return, this is set to TRUE iff the live property value already equalled the coerced new value, so the bridge skipped Prop.SetValue (no OnChange fires).
  Comparison is type-aware: string identity, integer/int64 equality (TAlphaColor/TColor as 32-bit equality), boolean equality, enum ordinal equality, set ordinal equality, float exact-bits equality (no epsilon — the AI sent a string, we coerce both sides through the same parser, so repeat-writes of the same string round-trip exactly).
  For unreadable properties (writable but no getter, rare) we cannot compare — fall through to the write, AElided stays FALSE.
  On FALSE return, AElided is FALSE. }
function TrySetGenericProperty(AInstance: TObject; const APropName, AStrValue: String;
                               OUT AErrCode: Integer; OUT AErrMsg: String;
                               OUT AFailedInstance: TObject;
                               OUT AElided: Boolean): Boolean;
var
  Ctx: TRttiContext;
  RT: TRttiType;
  Prop: TRttiProperty;
  IntVal: Integer;
  Int64Val: Int64;
  FloatVal: Double;
  BoolVal: Boolean;
  AlphaVal: TAlphaColor;
  ColorVal: TColor;
  EnumOrd: Integer;
  Code: Integer;
  Lower: String;
  DotPos: Integer;
  OuterName, InnerName: String;
  Inner: TObject;
  CurVal: TValue;
  CanRead: Boolean;
  TmpVal: TValue;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TrySetGenericProperty: VCL touched off the main thread');
  Result := FALSE;
  AErrCode := ErrRttiPropertyMissing;
  AErrMsg := '';
  AFailedInstance := AInstance;
  AElided := FALSE;

  { Dotted propName: 'Outer.Inner'.
    Resolve the outer here, then recurse onto the inner instance.
    We only support one level — a propName with 2+ dots is rejected with unsupported_action (avoid surprising the AI by silently doing arbitrarily-deep walks). }
  DotPos := Pos('.', APropName);
  if DotPos > 0 then
    begin
      OuterName := Copy(APropName, 1, DotPos - 1);
      InnerName := Copy(APropName, DotPos + 1, MaxInt);
      if Pos('.', InnerName) > 0 then
        begin
          AErrCode := ErrUnsupportedAction;
          AErrMsg := 'set_property supports at most one level of nesting; got "' + APropName + '"';
          exit;
        end;
      if (OuterName = '') or (InnerName = '') then
        begin
          AErrCode := ErrUnsupportedAction;
          AErrMsg := 'invalid dotted propName "' + APropName + '"';
          exit;
        end;
      Ctx := TRttiContext.Create;
      try
        RT := Ctx.GetType(AInstance.ClassType);
        if RT = NIL then
          begin
            AErrMsg := AInstance.ClassName + ' has no RTTI';
            exit;
          end;
        Prop := RT.GetProperty(OuterName);
        if Prop = NIL then
          begin
            { Outer name unknown — caller will attach availableProperties off AInstance, so the AI sees the OUTER class's surface (which is correct: that's where the typo is). }
            AErrMsg := AInstance.ClassName + ' has no published property "' + OuterName + '"';
            exit;
          end;
        if Prop.PropertyType.TypeKind <> tkClass then
          begin
            AErrCode := ErrUnsupportedAction;
            AErrMsg := AInstance.ClassName + '.' + OuterName + ' is not a class-typed property (dotted propName requires tkClass outer)';
            exit;
          end;
        if not Prop.IsReadable then
          begin
            AErrCode := ErrUnsupportedAction;
            AErrMsg := AInstance.ClassName + '.' + OuterName + ' is not readable';
            exit;
          end;
        try
          Inner := Prop.GetValue(AInstance).AsObject;
        except
          on E: Exception do
            begin
              AErrCode := ErrUnsupportedAction;
              AErrMsg := AInstance.ClassName + '.' + OuterName + ' getter raised ' + E.ClassName;
              exit;
            end;
        end;
        if Inner = NIL then
          begin
            AErrCode := ErrUnsupportedAction;
            AErrMsg := AInstance.ClassName + '.' + OuterName + ' is nil';
            exit;
          end;
      finally
        Ctx.Free;
      end;
      { Parent<X> flipping happens in HandleSetProperty, on overall success only — see TurnOffParentInheritFor's header comment. }
      exit(TrySetGenericProperty(Inner, InnerName, AStrValue, AErrCode, AErrMsg, AFailedInstance, AElided));
    end;

  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(AInstance.ClassType);
    if RT = NIL then
      begin
        AErrMsg := AInstance.ClassName + ' has no RTTI';
        exit;
      end;
    Prop := RT.GetProperty(APropName);
    if Prop = NIL then
      begin
        AErrMsg := AInstance.ClassName + ' has no published property "' + APropName + '"';
        exit;
      end;
    if not Prop.IsWritable then
      begin
        AErrCode := ErrUnsupportedAction;
        AErrMsg := AInstance.ClassName + '.' + APropName + ' is read-only';
        exit;
      end;

    { Read the live value once, up front, so each branch can elide when the coerced new value equals it.
      Some properties are writable but raise on read (rare — defensive setters).
      On read failure CanRead stays FALSE and the write goes through unconditionally (i.e. elision is a TRUE-positive optimization; never a FALSE-positive that drops a needed write). }
    CanRead := FALSE;
    if Prop.IsReadable then
      begin
        try
          CurVal := Prop.GetValue(AInstance);
          CanRead := TRUE;
        except
          BridgeLogWarn('bridge', 'TrySetGenericProperty: ' + AInstance.ClassName + '.' + APropName + ' getter raised ' + ExceptObject.ClassName + ', the write goes through without elision');
          CanRead := FALSE;
        end;
      end;

    case Prop.PropertyType.TypeKind of
      tkString, tkLString, tkWString, tkUString:
      begin
        if CanRead and (CurVal.AsString = AStrValue) then
          begin
            AElided := TRUE;
            exit(TRUE);
          end;
        Prop.SetValue(AInstance, AStrValue);
        exit(TRUE);
      end;

      tkInteger:
      begin
        { TAlphaColor (System.UITypes.TAlphaColor = type Cardinal).
          Route through TryParseAlphaColor so the AI can pass '#FF8000' (6-digit RGB, full alpha), '#80FF8000' (8-digit ARGB), 'claSkyBlue', or a raw decimal/$hex integer.
          Detected by type handle, not class name. }
        if Prop.PropertyType.Handle = TypeInfo(TAlphaColor) then
          begin
            if not TryParseAlphaColor(AStrValue, AlphaVal) then
              begin
                AErrCode := ErrUnsupportedAction;
                AErrMsg := APropName + ' expects a TAlphaColor value (e.g. "#FF8000", "#80FF8000", "claSkyBlue", or a numeric color); got "' + AStrValue + '"';
                exit;
              end;
            if CanRead and (TAlphaColor(CurVal.AsOrdinal) = AlphaVal) then
              begin
                AElided := TRUE;
                exit(TRUE);
              end;
            Prop.SetValue(AInstance, TValue.From<TAlphaColor>(AlphaVal));
            exit(TRUE);
          end;
        { TColor (System.UITypes.TColor = type LongInt, VCL convention).
          Route through TryParseColor so the AI can pass 'clRed', 'clBtnFace', '#FF0080', '$00800080', or a decimal.
          Detected by type handle, not class name. }
        if Prop.PropertyType.Handle = TypeInfo(TColor) then
          begin
            if not TryParseColor(AStrValue, ColorVal) then
              begin
                AErrCode := ErrUnsupportedAction;
                AErrMsg := APropName + ' expects a TColor value (e.g. "clRed", "clBtnFace", "#FF0080", or a numeric color); got "' + AStrValue + '"';
                exit;
              end;
            if CanRead and (TColor(CurVal.AsOrdinal) = ColorVal) then
              begin
                AElided := TRUE;
                exit(TRUE);
              end;
            Prop.SetValue(AInstance, TValue.From<TColor>(ColorVal));
            exit(TRUE);
          end;
        Val(AStrValue, IntVal, Code);
        if Code <> 0 then
          begin
            AErrCode := ErrUnsupportedAction;
            AErrMsg := APropName + ' expects an integer; got "' + AStrValue + '"';
            exit;
          end;
        if CanRead and (CurVal.AsInteger = IntVal) then
          begin
            AElided := TRUE;
            exit(TRUE);
          end;
        Prop.SetValue(AInstance, IntVal);
        exit(TRUE);
      end;

      tkInt64:
      begin
        Val(AStrValue, Int64Val, Code);
        if Code <> 0 then
          begin
            AErrCode := ErrUnsupportedAction;
            AErrMsg := APropName + ' expects an int64; got "' + AStrValue + '"';
            exit;
          end;
        if CanRead and (CurVal.AsInt64 = Int64Val) then
          begin
            AElided := TRUE;
            exit(TRUE);
          end;
        Prop.SetValue(AInstance, Int64Val);
        exit(TRUE);
      end;

      tkEnumeration:
        if Prop.PropertyType.Handle = TypeInfo(Boolean)
        then
          begin
            Lower := LowerCase(AStrValue);
            if (Lower = 'true') or (Lower = '1')
            then BoolVal := TRUE
            else
              if (Lower = 'false') or (Lower = '0')
              then BoolVal := FALSE
              else
                begin
                  AErrCode := ErrUnsupportedAction;
                  AErrMsg := APropName + ' expects boolean (true/false); got "' + AStrValue + '"';
                  exit;
                end;
            if CanRead and (CurVal.AsBoolean = BoolVal) then
              begin
                AElided := TRUE;
                exit(TRUE);
              end;
            Prop.SetValue(AInstance, BoolVal);
            exit(TRUE);
          end
        else
          if IsBoolFamilyType(Prop.PropertyType.Handle)
          then
            begin
            { ByteBool/WordBool/LongBool are tkEnumeration, and the generic enum path below cannot write TRUE to them: GetEnumValue answers 'True' with -1, which is also its not-found result, so the EnumOrd<0 fallback runs Val('True'), fails, and reports -32005; any other non-numeric string reaches a bare StrToInt inside GetEnumValue and raises EConvertError (System.TypInfo.pas, Delphi 13), escaping as -32603.
              Reachable on a shipped component: TADOCommand.Prepared is a published WordBool (Data.Win.ADODB.pas).
              It is also the read/write round trip - read_property renders this family through GetEnumName, which returns BooleanIdents[Value <> 0] = 'True'/'False'.
              Matched by BaseType (see IsBoolFamilyType), which also catches a strong alias such as `type TFlag = type WordBool`, NOT by the RTL's own MinValue < 0 test: a normal enumeration may legally carry a negative ordinal (the RTL declares such types itself - UCollationResult in System.Internal.ICU.pas), and catching those here would turn set_property(<that enum>, '1') into a silent write of -1. }
              Lower := LowerCase(AStrValue);
              if (Lower = 'true') or (Lower = '1') or (Lower = '-1')
              then BoolVal := TRUE
              else
                if (Lower = 'false') or (Lower = '0')
                then BoolVal := FALSE
                else
                  begin
                    AErrCode := ErrUnsupportedAction;
                    AErrMsg := APropName + ' expects boolean (true/false); got "' + AStrValue + '"';
                    exit;
                  end;
              if CanRead and ((CurVal.AsOrdinal <> 0) = BoolVal) then
                begin
                  AElided := TRUE;
                  exit(TRUE);
                end;
            { TRUE is all-bits-set (-1) for this family, not 1 - the OLE VARIANT_BOOL convention the COM consumers of these properties compare against. }
              if BoolVal
              then Prop.SetValue(AInstance, TValue.FromOrdinal(Prop.PropertyType.Handle, -1))
              else Prop.SetValue(AInstance, TValue.FromOrdinal(Prop.PropertyType.Handle, 0));
              exit(TRUE);
            end
          else
            begin
              { Try identifier first (e.g. 'poDesigned'); fall back to ordinal.
                GetEnumValue is not exception-free: for an enumeration whose MinValue is negative it skips the name list and runs a bare StrToInt on the string (System.TypInfo.pas, Delphi 13), which raises EConvertError on any identifier.
                Treat that as "no such identifier" and let the ordinal fallback below decide, so the coercion lane answers -32005 instead of leaking -32603. }
              try
                EnumOrd := GetEnumValue(Prop.PropertyType.Handle, AStrValue);
              except
                on EConvertError do
                  EnumOrd := -1;
              end;
              if EnumOrd < 0 then
                begin
                  Val(AStrValue, IntVal, Code);
                  if Code <> 0 then
                    begin
                      AErrCode := ErrUnsupportedAction;
                      AErrMsg := APropName + ' expects an enum identifier or ordinal; got "' + AStrValue + '"' + AllowedNamesText(Prop.PropertyType.Handle);
                      exit;
                    end;
                  { TValue.FromOrdinal does not check the range (System.Rtti.pas), so an ordinal outside the enumeration would be written as is. }
                  if (IntVal < TRttiOrdinalType(Prop.PropertyType).MinValue) or (IntVal > TRttiOrdinalType(Prop.PropertyType).MaxValue) then
                    begin
                      AErrCode := ErrUnsupportedAction;
                      AErrMsg := APropName + ' expects an ordinal in ' + IntToStr(TRttiOrdinalType(Prop.PropertyType).MinValue) + '..' + IntToStr(TRttiOrdinalType(Prop.PropertyType).MaxValue) + '; got "' + AStrValue + '"' + AllowedNamesText(Prop.PropertyType.Handle);
                      exit;
                    end;
                  EnumOrd := IntVal;
                end;
              if CanRead and (CurVal.AsOrdinal = EnumOrd) then
                begin
                  AElided := TRUE;
                  exit(TRUE);
                end;
              Prop.SetValue(AInstance, TValue.FromOrdinal(Prop.PropertyType.Handle, EnumOrd));
              exit(TRUE);
            end;

      tkSet:
      begin
        { Accept '[a,b]' (canonical form emitted by SetToString), 'a,b' (bare list), '[]' (empty set), or a numeric ordinal.
          StringToSet wants the bracket form, so wrap a bare list before passing.
          Identifiers are case-insensitive — match Delphi's own behavior for enum identifiers.
          NOTE: TValue.FromOrdinal raises EInvalidCast for tkSet typeinfo (see System.Rtti.pas, FromOrdinal restricts to [tkInteger,tkChar,tkWChar,tkEnumeration,tkInt64]).
          Use TValue.Make with a pointer to the ordinal sized to the set's storage width. }
        Lower := Trim(AStrValue);
        if (Lower <> '') and (Lower[1] <> '[') then
          begin
            // Plain ordinal? Use it directly without StringToSet.
            Val(Lower, IntVal, Code);
            if Code = 0 then
              begin
                if CanRead and (Integer(CurVal.GetReferenceToRawData^) = IntVal) then
                  begin
                    AElided := TRUE;
                    exit(TRUE);
                  end;
                TValue.Make(@IntVal, Prop.PropertyType.Handle, TmpVal);
                Prop.SetValue(AInstance, TmpVal);
                exit(TRUE);
              end;
            // Bare identifier list — wrap it for StringToSet.
            Lower := '[' + Lower + ']';
          end;
        try
          IntVal := StringToSet(Prop.PropertyType.Handle, Lower);
        except
          on E: Exception do
            begin
              AErrCode := ErrUnsupportedAction;
              AErrMsg := APropName + ' expects a set literal like "[biSystemMenu,biMinimize]"; got "' + AStrValue + '"' + AllowedNamesText(Prop.PropertyType.Handle);
              exit;
            end;
        end;
        { Sets are stored as ordinal bitfields.
          Compare via the raw ordinal so [fcRed,fcBlue] = [fcBlue,fcRed] elides correctly (StringToSet normalizes). }
        if CanRead and (Integer(CurVal.GetReferenceToRawData^) = IntVal) then
          begin
            AElided := TRUE;
            exit(TRUE);
          end;
        TValue.Make(@IntVal, Prop.PropertyType.Handle, TmpVal);
        Prop.SetValue(AInstance, TmpVal);
        exit(TRUE);
      end;

      tkFloat:
      begin
        if not TryStrToFloat(AStrValue, FloatVal, FormatSettings.Invariant) then
          begin
            AErrCode := ErrUnsupportedAction;
            AErrMsg := APropName + ' expects a number; got "' + AStrValue + '"';
            exit;
          end;
        { Exact-bits equality (no epsilon).
          For tkFloat properties typed as Double or Extended a resend of the same string round-trips and elides; for Single-typed properties decimals that aren't exactly representable in Single (e.g. 0.1) will not elide on resend because the stored Single, widened back to Extended for comparison, differs from the parsed Double.
          That's harmless — the write goes through.
          An epsilon would be worse: it would silently swallow small intentional nudges.
          AsExtended is the canonical accessor for all tkFloat including TDateTime; works regardless of underlying Single/Double/Extended. }
        if CanRead and (CurVal.AsExtended = FloatVal) then
          begin
            AElided := TRUE;
            exit(TRUE);
          end;
        Prop.SetValue(AInstance, FloatVal);
        exit(TRUE);
      end;
    else
      AErrCode := ErrUnsupportedAction;
      AErrMsg := APropName + ' has unsupported type kind (' + IntToStr(Ord(Prop.PropertyType.TypeKind)) + ' — use a dotted propName like "Outer.Inner" if this is a class-typed property)';
      exit;
    end;
  finally
    Ctx.Free;
  end;
end;


// Set the published Checked property of a TCheckBox / TRadioButton / similar.
function TrySetCheckedProperty(AComp: TComponent; AValue: Boolean; OUT AErrCode: Integer): Boolean;
var
  Ctx: TRttiContext;
  RT: TRttiType;
  Prop: TRttiProperty;
  NewValue, Converted: TValue;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TrySetCheckedProperty: VCL touched off the main thread');
  Result := FALSE;
  AErrCode := ErrRttiPropertyMissing;
  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(AComp.ClassType);
    if RT = NIL then exit;
    NewValue := AValue;
    Prop := RT.GetProperty('Checked');
    if not TryConvertForWrite(Prop, NewValue, Converted) then exit;   // a non-Boolean Checked counts as missing
    if not Prop.IsWritable then
      begin
        AErrCode := ErrUnsupportedAction;
        exit;
      end;
    Prop.SetValue(AComp, Converted);
    Result := TRUE;
  finally
    Ctx.Free;
  end;
end;


// Read the published Checked property. FALSE when the component has none, or one that is not a Boolean.
function TryGetCheckedProperty(AComp: TComponent; OUT AValue: Boolean): Boolean;
var
  Ctx: TRttiContext;
  RT: TRttiType;
  Prop: TRttiProperty;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TryGetCheckedProperty: VCL touched off the main thread');
  Result := FALSE;
  AValue := FALSE;
  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(AComp.ClassType);
    if RT = NIL then exit;
    Prop := RT.GetProperty('Checked');
    if not IsReadableBooleanProp(Prop) then exit;   // a non-Boolean Checked counts as missing
    AValue := Prop.GetValue(AComp).AsBoolean;
    Result := TRUE;
  finally
    Ctx.Free;
  end;
end;


// Leaf name for a path segment: real Name when present, else synthetic '@TButton#N'.
function LeafNameFor(AComp: TComponent): String;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'LeafNameFor: VCL touched off the main thread');
  if AComp.Name = ''
  then Result := SyntheticIdFor(AComp)
  else Result := AComp.Name;
end;


{ The path list_tree gives AComp: the name of the nearest form in its owner chain, then the owner chain down to AComp.
  '' when that chain reaches no form (owned by Application, by a data module, or by nobody). }
function OwnerPathFor(AComp: TComponent): String;
var
  Cur: TComponent;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'OwnerPathFor: VCL touched off the main thread');
  if AComp is TCustomForm then exit(AComp.Name);
  Result := LeafNameFor(AComp);
  Cur := AComp.Owner;
  while Cur <> NIL do
    begin
      if Cur is TCustomForm then exit(Cur.Name + '.' + Result);
      Result := LeafNameFor(Cur) + '.' + Result;
      Cur := Cur.Owner;
    end;
  Result := '';
end;


// How the AI can name AComp: its owner path, or its bare name/class when no form owns it.
function ReferenceFor(AComp: TComponent): String;
begin
  Result := OwnerPathFor(AComp);
  if Result = ''
  then
    if AComp.Name <> ''
    then Result := AComp.Name
    else Result := AComp.ClassName;
end;


{ Resolves APath for a command handler.
  On a miss it fills AResp (Ok=FALSE) with -32001 not_found, or with -32002 ambiguous_path when the visual-parent fallback of FindComponentByPath matched more than one control. }
function ResolvePathOrFail(const APath: String; var AResp: TBridgeResponse): TComponent;
var
  Matches: TList;
  i: Integer;
  Candidates: String;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'ResolvePathOrFail: VCL touched off the main thread');
  Matches := TList.Create;
  try
    Result := FindComponentByPath(APath, Matches);
    if Result <> NIL then exit;

    AResp.Ok := FALSE;
    if Matches.Count < 2 then
      begin
        AResp.ErrorCode := ErrNotFound;
        AResp.ErrorMessage := 'no component matches ' + APath;
        exit;
      end;

    Candidates := '';
    for i := 0 to Matches.Count - 1 do
      begin
        if Candidates <> ''
        then Candidates := Candidates + ', ';
        Candidates := Candidates + ReferenceFor(TComponent(Matches[i]));
      end;
    AResp.ErrorCode := ErrAmbiguousPath;
    AResp.ErrorMessage := APath + ' is ambiguous: ' + IntToStr(Matches.Count) + ' controls shown there match it (' + Candidates + '). Use one of these paths instead.';
  finally
    FreeAndNil(Matches);
  end;
end;


// TRUE when AComp is ARoot or sits anywhere in ARoot's owner tree.
function IsInOwnerTree(AComp, ARoot: TComponent): Boolean;
var
  Cur: TComponent;
begin
  Cur := AComp;
  while Cur <> NIL do
    begin
      if Cur = ARoot then exit(TRUE);
      Cur := Cur.Owner;
    end;
  Result := FALSE;
end;


{ list_tree 'parent' field, added only for a re-parented control: one whose visual parent lies outside the owner tree of the node it is listed under (AListedUnder; NIL for a form node).
  Other nodes stay as they were, because every extra field costs the AI tokens on every list_tree call.
  The value is the parent's own list_tree path; a parent that no form owns has no such path, and then the field is left out. }
procedure AddReparentedField(ANode: TJSONObject; AComp, AListedUnder: TComponent);
var
  VisualParent: TWinControl;
  ParentPath: String;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'AddReparentedField: VCL touched off the main thread');
  if not (AComp is TControl) then exit;
  VisualParent := TControl(AComp).Parent;
  if VisualParent = NIL then exit;
  if (AListedUnder <> NIL) and IsInOwnerTree(VisualParent, AListedUnder) then exit;
  ParentPath := OwnerPathFor(VisualParent);
  if ParentPath <> ''
  then ANode.AddPair('parent', ParentPath);
end;


{ Build a JSON node for one component.
  Unnamed components are emitted with a synthetic name '@ClassName#Index' (also usable as a path leaf) plus a 'synthetic: true' flag so callers can distinguish.
  'path' is the full dotted path the AI can paste back into click/get_text/set_text args. }
function BuildComponentNode(const AFormName, ANodePath: String; AComp: TComponent): TJSONObject;
var
  S, HintText: String;
  B: Boolean;
  NodeName: String;
  IsSynthetic: Boolean;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'BuildComponentNode: VCL touched off the main thread');
  IsSynthetic := AComp.Name = '';
  NodeName := LeafNameFor(AComp);
  Result := TJSONObject.Create;
  Result.AddPair('form', AFormName);
  Result.AddPair('name', NodeName);
  Result.AddPair('path', ANodePath);
  Result.AddPair('class', AComp.ClassName);
  if IsSynthetic
  then Result.AddPair('synthetic', TJSONBool.Create(TRUE));
  { A TEdgeBrowser's Text runs a script in the page and waits until the page answers: the node gets no 'text', get_text reads it on request. }
  if IsEdgeBrowserClass(AComp.ClassType) or not TryGetTextProperty(AComp, S)
  then S := ''
  else Result.AddPair('text', S);
  // 'hint' only when it says something 'text' does not: every extra field costs the AI tokens on every list_tree call.
  if TryGetHint(AComp, HintText) and (HintText <> S)
  then Result.AddPair('hint', HintText);
  if TryGetEnabled(AComp, B)
  then Result.AddPair('enabled', TJSONBool.Create(B));
  if TryGetVisible(AComp, B)
  then Result.AddPair('visible', TJSONBool.Create(B));
end;


{ The path filter of list_tree.
  TRUE when AComp is ARoot or reaches it through a chain of owners and visual parents, in any mix: TComponent.Owner, TControl.Parent, and for a TMenuItem its parent item and its menu.
  A control owned by the form but shown inside a panel lies under that panel, so the filter shrinks a form whose controls are all owned flat by the form.
  ASeen holds the components this query already tried, so each is walked once and a cycle cannot loop. }
function LiesUnder(AComp, ARoot: TComponent; ASeen: TList): Boolean;
begin
  if AComp = NIL then EXIT(FALSE);
  if AComp = ARoot then EXIT(TRUE);
  if ASeen.IndexOf(AComp) >= 0 then EXIT(FALSE);
  ASeen.Add(AComp);
  Result := LiesUnder(AComp.Owner, ARoot, ASeen);
  if not Result and (AComp is TControl)
  then Result := LiesUnder(TControl(AComp).Parent, ARoot, ASeen);
  if not Result and (AComp is TMenuItem)
  then Result := LiesUnder(TMenuItem(AComp).Parent, ARoot, ASeen) or LiesUnder(TMenuItem(AComp).GetParentMenu, ARoot, ASeen);
end;


{ TRUE when list_tree lists AComp: always without a path filter (ARoot = NIL), else only when AComp lies under ARoot. }
function KeptByPathFilter(AComp, ARoot: TComponent; ASeen: TList): Boolean;
begin
  if ARoot = NIL then EXIT(TRUE);
  ASeen.Clear;
  Result := LiesUnder(AComp, ARoot, ASeen);
end;


{ DB grids (TDBGrid and its descendants) have no Text/Caption, so get_text reads what the grid shows: the column titles and the records in the grid's buffer.
  Resolved purely via RTTI, like the data-aware helpers above, so the bridge stays free of Data.DB and Vcl.DBGrids.
  The records are read the way TCustomDBGrid.DrawCell reads them: DataLink.ActiveRecord is pointed at each buffered record in turn and restored afterwards.
  That moves no cursor, fetches nothing and fires no dataset event.
  There is no public route to the link (TCustomDBGrid.DataLink and TDataSource.DataLinks are protected), so it is taken from the private field TCustomDBGrid.FDataLink (the same in Delphi 11, 12 and 13).
  Only get_text calls this (and wait_for, which polls get_text): list_tree must not carry the content of every grid. }

// AClass or its nearest ancestor named AName, NIL when there is none; matched by class name, so the bridge does not link the unit that declares it.
function FindClassByName(AClass: TClass; const AName: String): TClass;
begin
  Result := AClass;
  while (Result <> NIL) and not Result.ClassNameIs(AName) do
    Result := Result.ClassParent;
end;


{ The TDataLink of a DB grid, read from the field FDataLink that TCustomDBGrid itself declares.
  The field is looked up on the RTTI type of TCustomDBGrid, not of the instance: a descendant grid may declare an FDataLink of its own, and TRttiType.GetField returns the first match from the instance's class upward.
  NIL, with one warning in the log, when the field is missing or does not hold a TDataLink. }
function GetDBGridDataLink(AGrid: TComponent; AGridClass: TClass; const ACtx: TRttiContext): TObject;
var
  RT: TRttiType;
  F, LinkField: TRttiField;
  V: TValue;
begin
  Result := NIL;
  LinkField := NIL;
  RT := ACtx.GetType(AGridClass);
  if RT <> NIL then
    for F in RT.GetDeclaredFields do
      if SameText(F.Name, 'FDataLink') then
        begin
          LinkField := F;
          Break;
        end;
  if (LinkField <> NIL) and (LinkField.FieldType <> NIL) and (LinkField.FieldType.TypeKind = tkClass) then
    begin
      V := LinkField.GetValue(AGrid);
      if V.Kind = tkClass
      then Result := V.AsObject;
    end;
  if (Result <> NIL) and (FindClassByName(Result.ClassType, 'TDataLink') = NIL)
  then Result := NIL;
  if Result = NIL
  then BridgeLogWarn('bridge', 'get_text: ' + AGrid.ClassName + ' has no TDataLink in TCustomDBGrid.FDataLink, so the grid cannot be read');
end;


{ AText: one line per row, cells separated by Tab, lines by #10; the first line holds the column titles.
  A Tab or a line break inside a cell is replaced with a space.
  Hidden columns are left out. A cell reads as Field.DisplayText, so OnGetText handlers run as they do when the grid paints.
  An OnGetText that raises ends the read: the exception leaves this routine after ActiveRecord is restored, and get_text answers an error.
  ARowCount is the number of records in the grid's buffer (the rows it can show without scrolling), 0 for a closed dataset.
  ACurrentRow is the 0-based index of the current record among them, -1 when there is none.
  In the key-entry state (dsSetKey) TDataLink itself answers RecordCount 1 and ActiveRecord 0 and ignores an ActiveRecord write (Data.DB.pas), so the one row read is the record the dataset exposes then.
  FALSE when AComp is not a DB grid, has no readable Columns collection, or its data link cannot be reached.
  Every value is tested for its type before it is read, so a class with unexpected property types raises nothing (GitHub issue 2). }
function TryGetDBGridText(AComp: TComponent; OUT AText: String; OUT ARowCount, ACurrentRow: Integer): Boolean;

  function Cell(const S: String): String;
  begin
    Result := S.Replace(#13#10, ' ').Replace(#9, ' ').Replace(#13, ' ').Replace(#10, ' ');
  end;

  function IsObj(const V: TValue): Boolean;
  begin
    Result := (V.Kind = tkClass) and (V.AsObject <> NIL);
  end;

var
  Ctx: TRttiContext;
  GridClass: TClass;
  RT: TRttiType;
  ActiveRecProp, Prop: TRttiProperty;
  V: TValue;
  Columns: TCollection;
  Col, Link: TObject;
  Fields: TArray<TObject>;            // the TField of each visible column; NIL for a column without a field
  TextProps: TArray<TRttiProperty>;   // DisplayText of that field; NIL where it is not a readable string
  Line: String;
  SavedRecord, ColCount, i, j: Integer;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TryGetDBGridText: VCL touched off the main thread');
  Result := FALSE;
  AText := '';
  ARowCount := 0;
  ACurrentRow := -1;
  GridClass := FindClassByName(AComp.ClassType, 'TCustomDBGrid');
  if GridClass = NIL then exit;
  if not TryReadProp(AComp, 'Columns', V) or not IsObj(V) or not (V.AsObject is TCollection) then exit;
  Columns := TCollection(V.AsObject);

  Ctx := TRttiContext.Create;
  try
    Link := GetDBGridDataLink(AComp, GridClass, Ctx);
    if Link = NIL then exit;
    RT := Ctx.GetType(Link.ClassType);
    if RT = NIL then exit;
    ActiveRecProp := RT.GetProperty('ActiveRecord');
    if (ActiveRecProp = NIL) or not ActiveRecProp.IsReadable or not ActiveRecProp.IsWritable
    or (ActiveRecProp.PropertyType = NIL) or (ActiveRecProp.PropertyType.TypeKind <> tkInteger) then
      begin
        BridgeLogWarn('bridge', 'get_text: ' + Link.ClassName + ' has no Integer ActiveRecord property, so the grid cannot be read');
        exit;
      end;

    Line := '';
    ColCount := 0;
    SetLength(Fields, Columns.Count);
    SetLength(TextProps, Columns.Count);
    for i := 0 to Columns.Count - 1 do
      begin
        Col := Columns.Items[i];
        if TryReadProp(Col, 'Visible', V) and IsBoolType(V.TypeInfo) and not V.AsBoolean then Continue;
        if ColCount > 0
        then Line := Line + #9;
        if TryReadProp(Col, 'Title', V) and IsObj(V) and TryReadProp(V.AsObject, 'Caption', V) and (V.Kind = tkUString)
        then Line := Line + Cell(V.AsString);
        Fields[ColCount] := NIL;
        TextProps[ColCount] := NIL;
        if TryReadProp(Col, 'Field', V) and IsObj(V) then
          begin
            Prop := Ctx.GetType(V.AsObject.ClassType).GetProperty('DisplayText');
            if IsReadableStringProp(Prop) then
              begin
                Fields[ColCount] := V.AsObject;
                TextProps[ColCount] := Prop;
              end;
          end;
        Inc(ColCount);
      end;
    AText := Line;
    Result := TRUE;

    // Active first: the ActiveRecord of a link without an open dataset says nothing.
    if not TryReadProp(Link, 'Active', V) or not IsBoolType(V.TypeInfo) or not V.AsBoolean then exit;
    if not TryReadProp(Link, 'RecordCount', V) or (V.Kind <> tkInteger) then exit;
    ARowCount := V.AsInteger;
    SavedRecord := ActiveRecProp.GetValue(Link).AsInteger;
    if (SavedRecord >= 0) and (SavedRecord < ARowCount)
    then ACurrentRow := SavedRecord;
    try
      for i := 0 to ARowCount - 1 do
        begin
          ActiveRecProp.SetValue(Link, i);
          Line := '';
          for j := 0 to ColCount - 1 do
            begin
              if j > 0
              then Line := Line + #9;
              if Fields[j] = NIL then Continue;
              // DisplayText runs the field's OnGetText, which is app code. An exception is not caught here: the finally below restores ActiveRecord, and the worker answers it as an error.
              Line := Line + Cell(TextProps[j].GetValue(Fields[j]).AsString);
            end;
          AText := AText + #10 + Line;
        end;
    finally
      ActiveRecProp.SetValue(Link, SavedRecord);
    end;
  finally
    Ctx.Free;
  end;
end;


{ Command handlers — invoked on the main thread ------------------------ }

{ Recurse a component tree, emitting one JSON node per component.
  AParentPath is the dotted path of AParent (the container).
  AVisited prevents cycles (defensive — a TComponent.FOwner chain should never cycle, but we walk arbitrary containers).
  ARoot is the path filter (NIL = none): the walk still visits every component, so each node and its path are the same as without the filter, but only the nodes under ARoot are emitted. }
procedure WalkComponents(AFormName, AParentPath: String; AParent: TComponent;
                         AItems: TJSONArray; AVisited: TList; ARoot: TComponent; ASeen: TList);
var
  j: Integer;
  Child: TComponent;
  ChildPath: String;
  Node: TJSONObject;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'WalkComponents: VCL touched off the main thread');
  for j := 0 to AParent.ComponentCount - 1 do
    begin
      Child := AParent.Components[j];
      if AVisited.IndexOf(Child) >= 0 then Continue;
      AVisited.Add(Child);
      ChildPath := AParentPath + '.' + LeafNameFor(Child);
      if KeptByPathFilter(Child, ARoot, ASeen) then
        begin
          Node := BuildComponentNode(AFormName, ChildPath, Child);
          AItems.AddElement(Node);   // AItems owns Node from here, so a raise below cannot leak it
          AddReparentedField(Node, Child, AParent);
        end;
      // Recurse into containers (frames, panels with owned children, nested data modules).
      if Child.ComponentCount > 0
      then WalkComponents(AFormName, ChildPath, Child, AItems, AVisited, ARoot, ASeen);
    end;
end;


// The names of all forms in Screen.Forms[], empty names included: for the form filter of list_tree.
function ScreenFormNames: TArray<String>;
var
  i: Integer;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'ScreenFormNames: VCL touched off the main thread');
  SetLength(Result, Screen.FormCount);
  for i := 0 to Screen.FormCount - 1 do
    Result[i] := Screen.Forms[i].Name;
end;


{ The node list_tree gives a form: the component fields, 'parent' for a form embedded in another form's panel, and 'guide' or 'guideError'.
  The caller owns the result. }
function BuildFormNode(AForm: TCustomForm): TJSONObject;
var
  Guide, GuideError: String;
begin
  Result := BuildComponentNode(AForm.Name, AForm.Name, AForm);
  try
    AddReparentedField(Result, AForm, NIL);
    if TryGetFormGuide(AForm, Guide, GuideError)
    then Result.AddPair('guide', Guide)
    else
      if GuideError <> ''
      then Result.AddPair('guideError', GuideError);
  except
    FreeAndNil(Result);
    raise;
  end;
end;


{ # list_tree x, y: the control at a point }

const
  MaxHitDepth = 256;   // stops the walk on a corrupt Parent chain; real forms nest far less

{ TRUE when list_tree lists AComp at the path it gives it (OwnerPathFor) and that path leads back to AComp.
  FALSE for a control that no form owns (made with Create(NIL), or an internal part of another control): its path would lead nowhere. }
function PathLeadsBackTo(AComp: TComponent): Boolean;
var
  Path: String;
  Matches: TList;
begin
  Path := OwnerPathFor(AComp);
  if Path = '' then EXIT(FALSE);
  Matches := TList.Create;
  try
    Result := FindComponentByPath(Path, Matches) = AComp;
  finally
    FreeAndNil(Matches);
  end;
end;


{ The client rectangle of AWin, read without creating a window: Win32 GetClientRect when AWin has one, else its bounds.
  A form gives ClientWidth x ClientHeight, the restored size when it is minimized (TCustomForm.GetClientRect), the size screenshot gives too. }
function ClientRectOf(AWin: TWinControl): TRect;
begin
  if not AWin.HandleAllocated then EXIT(Rect(0, 0, AWin.Width, AWin.Height));
  if AWin is TCustomForm then EXIT(Rect(0, 0, AWin.ClientWidth, AWin.ClientHeight));
  Winapi.Windows.GetClientRect(AWin.Handle, Result);
end;


{ The child of AWin that shows at APt (client coordinates of AWin), NIL when none: the last child in Controls[] that is visible, whose bounds hold the point and whose CM_HITTEST says yes.
  Controls[] lists the controls without a window first, so the walk from the end tests the windowed children first, the topmost first, as TWinControl.ControlAtPos does.
  Own loop, not ControlAtPos: ControlAtPos reads ClientRect of each child, and TWinControl.GetClientRect calls Handle, which creates the window of a hidden child; it also tests the client size instead of the bounds, so a point on the border of an edit box would fall through to the parent. }
function ChildAtPoint(AWin: TWinControl; const APt: TPoint): TControl;
var
  i: Integer;
  C: TControl;
begin
  for i := AWin.ControlCount - 1 downto 0 do
    begin
      C := AWin.Controls[i];
      if not C.Visible then Continue;
      if not C.BoundsRect.Contains(APt) then Continue;
      if C.Perform(CM_HITTEST, 0, PointToLParam(Point(APt.X - C.Left, APt.Y - C.Top))) = 0 then Continue;
      EXIT(C);
    end;
  Result := NIL;
end;


{ The control of AForm that shows at APt (client coordinates of AForm), walked one level at a time.
  Never ControlAtPos with AllLevels: it searches inside every windowed child before it tests that child, so it finds controls on a hidden tab page or in a hidden panel (Footguns.md).
  The point goes one level down through MapWindowPoints, the inverse of the mapping screenshot path uses, so a border or a scrolled box counts; without both windows, Left and Top only.
  A point on the border of a container (outside its client rectangle) gives the container.
  Then the hit climbs through Parent until list_tree lists it at a path that leads back to it, at the latest to AForm. }
function ControlAtPoint(AForm: TCustomForm; const APt: TPoint): TControl;
var
  Win: TWinControl;
  Pt: TPoint;
  Hit: TControl;
  Depth: Integer;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'ControlAtPoint: VCL touched off the main thread');
  Result := AForm;
  Win := AForm;
  Pt := APt;
  for Depth := 1 to MaxHitDepth do
    begin
      if not ClientRectOf(Win).Contains(Pt) then Break;
      Hit := ChildAtPoint(Win, Pt);
      if Hit = NIL then Break;
      Result := Hit;
      if not (Hit is TWinControl) then Break;
      if Win.HandleAllocated and TWinControl(Hit).HandleAllocated
      then MapWindowPoints(Win.Handle, TWinControl(Hit).Handle, Pt, 1)
      else Pt := Point(Pt.X - Hit.Left, Pt.Y - Hit.Top);
      Win := TWinControl(Hit);
    end;

  while (Result <> AForm) and (Result.Parent <> NIL) and not PathLeadsBackTo(Result) do
    Result := Result.Parent;
end;


{ list_tree with x and y: the node of the control at that point of the first form named AFormName, as the full tree lists it.
  The node of a control is built like WalkComponents builds it (the form field is the nearest form in its owner chain), so it is byte-identical to the full tree; a form gets its form node.
  formsOnly and the path filter (APathRoot) still apply: the hit is dropped when they would drop it.
  The answer carries x and y too: an older bridge ignores them and returns the whole form, so the MCP tool tells the two answers apart by them. }
function HandleListTreeAt(const AReq: TBridgeRequest; const AFormName: String; AFormsOnly: Boolean; APathRoot: TComponent; AX, AY: Integer): TBridgeResponse;
var
  i: Integer;
  Form: TCustomForm;
  Hit: TControl;
  Path: String;
  Node, Wrap: TJSONObject;
  Items: TJSONArray;
  Seen: TList;
  Kept: Boolean;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'HandleListTreeAt must run on the main thread');
  Result := Default(TBridgeResponse);
  Result.Id := AReq.Id;

  Form := NIL;
  for i := 0 to Screen.FormCount - 1 do
    if SameText(Screen.Forms[i].Name, AFormName) then
      begin
        Form := Screen.Forms[i];
        Break;
      end;
  Assert(Form <> NIL, 'HandleListTreeAt: CheckListTreeFormFilter let an unknown form through');
  if not Form.HandleAllocated then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrUnsupportedAction;
      Result.ErrorMessage := 'list_tree: ' + Form.Name + ' has no window yet (it was never shown), so no control shows at a point';
      EXIT;
    end;
  if not Rect(0, 0, Form.ClientWidth, Form.ClientHeight).Contains(Point(AX, AY)) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrNotFound;
      Result.ErrorMessage := ListTreePointOutsideText(Form.Name, AX, AY, Form.ClientWidth, Form.ClientHeight);
      EXIT;
    end;

  Hit := ControlAtPoint(Form, Point(AX, AY));
  Seen := TList.Create;
  try
    Kept := ((not AFormsOnly) or (Hit is TCustomForm)) and KeptByPathFilter(Hit, APathRoot, Seen);
  finally
    FreeAndNil(Seen);
  end;

  Wrap := TJSONObject.Create;
  try
    Items := TJSONArray.Create;
    Wrap.AddPair('components', Items);   // Wrap owns Items from here
    if Kept then
      if Hit is TCustomForm
      then Items.AddElement(BuildFormNode(TCustomForm(Hit)))
      else
        begin
          Path := OwnerPathFor(Hit);
          Node := BuildComponentNode(Copy(Path, 1, Pos('.', Path) - 1), Path, Hit);
          Items.AddElement(Node);   // Items owns Node from here
          AddReparentedField(Node, Hit, Hit.Owner);
        end;
    Wrap.AddPair('x', TJSONNumber.Create(AX));
    Wrap.AddPair('y', TJSONNumber.Create(AY));
  except
    FreeAndNil(Wrap);
    raise;
  end;
  Result.Ok := TRUE;
  Result.ResultJson := Wrap;
end;


{ Optional args: form (only the nodes of the forms with that name, case-insensitive), formsOnly (only the form nodes) and path (only the node at that path and what lies under it, LiesUnder).
  The filters combine: a node is listed only when every filter given keeps it.
  x and y (with form): only the control at that point, HandleListTreeAt.
  Without them the answer is the whole tree, as it always was. }
function HandleListTree(const AReq: TBridgeRequest): TBridgeResponse;
var
  PathRoot: TComponent;
  Seen: TList;
  Items: TJSONArray;
  Wrap, FormNode: TJSONObject;
  Visited: TList;
  i: Integer;
  Form: TCustomForm;
  FormFilter, PathFilter, ArgError: String;
  FormsOnly, HasPoint: Boolean;
  X, Y: Integer;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'HandleListTree must run on the main thread');
  Result := Default(TBridgeResponse);
  Result.Id := AReq.Id;

  if not TryParseListTreeArgs(AReq.Args, FormFilter, FormsOnly, PathFilter, ArgError)
  or not TryParseListTreePointArgs(AReq.Args, FormFilter, HasPoint, X, Y, ArgError) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := ArgError;
      EXIT;
    end;
  // Checked before Items exists, so the not_found answer allocates nothing.
  if not CheckListTreeFormFilter(FormFilter, ScreenFormNames, ArgError) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrNotFound;
      Result.ErrorMessage := ArgError;
      EXIT;
    end;
  // The path filter resolves like the path of every other command: -32001 or -32002, before any JSON is built.
  PathRoot := NIL;
  if PathFilter <> '' then
    begin
      PathRoot := ResolvePathOrFail(PathFilter, Result);
      if PathRoot = NIL then EXIT;
    end;
  if HasPoint then EXIT(HandleListTreeAt(AReq, FormFilter, FormsOnly, PathRoot, X, Y));
  Result.Ok := TRUE;

  Seen := TList.Create;
  try
  Items := TJSONArray.Create;
  try
    { Each form gets its own Visited set so a component reachable from two forms doesn't get truncated from the second tree.
      The cycle guard is per-form too — the only legitimate "cycle" is within a single ownership graph. }
    for i := 0 to Screen.FormCount - 1 do
      begin
        Form := Screen.Forms[i];
        // Every form with that name: a form name is unique only among the components of one owner.
        if (FormFilter <> '') and not SameText(Form.Name, FormFilter) then Continue;
        Visited := TList.Create;
        try
          { Emit the form as its own node first.
            Its Caption read may AV on an unrealized form — TryGetTextProperty swallows that and the node simply lacks a `text` field.
            Then recurse owned components (including frames). }
          Visited.Add(Form);
          if KeptByPathFilter(Form, PathRoot, Seen) then
            begin
              FormNode := BuildFormNode(Form);
              Items.AddElement(FormNode);
            end;
          if not FormsOnly
          then WalkComponents(Form.Name, Form.Name, Form, Items, Visited, PathRoot, Seen);
        finally
          FreeAndNil(Visited);
        end;
      end;
    Wrap := TJSONObject.Create;
    Wrap.AddPair('components', Items);
    Items := NIL;             // ownership moved to Wrap
    Result.ResultJson := Wrap;
  except
    { Defensive: if any helper raised (e.g. an exotic published getter), free Items on the way out.
      The worker's outer try/except still converts this to an error response over the wire. }
    FreeAndNil(Items);
    raise;
  end;
  finally
    FreeAndNil(Seen);
  end;
end;


function HandleGetText(const AReq: TBridgeRequest): TBridgeResponse;
var
  PathVal: TJSONValue;
  Path, Text: String;
  Comp: TComponent;
  Wrap: TJSONObject;
  IsGrid: Boolean;
  GridRows, GridCurrentRow: Integer;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'HandleGetText must run on the main thread');
  Result := Default(TBridgeResponse);
  Result.Id := AReq.Id;

  if AReq.Args = NIL then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'get_text requires args.path';
      exit;
    end;
  PathVal := AReq.Args.GetValue('path');
  if not (PathVal is TJSONString) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'get_text requires args.path (string)';
      exit;
    end;
  Path := TJSONString(PathVal).Value;

  Comp := ResolvePathOrFail(Path, Result);
  if Comp = NIL then exit;

  IsGrid := FALSE;
  if not TryGetTextProperty(Comp, Text) then
    begin
      IsGrid := TryGetDBGridText(Comp, Text, GridRows, GridCurrentRow);
      if not IsGrid then
        begin
          Result.Ok := FALSE;
          Result.ErrorCode := ErrRttiPropertyMissing;
          Result.ErrorMessage := Comp.ClassName + ' has no readable Text/Caption property';
          exit;
        end;
    end;

  Wrap := TJSONObject.Create;
  Wrap.AddPair('text', Text);
  if IsGrid then
    begin
      Wrap.AddPair('rows', TJSONNumber.Create(GridRows));
      Wrap.AddPair('currentRow', TJSONNumber.Create(GridCurrentRow));
    end;
  Result.Ok := TRUE;
  Result.ResultJson := Wrap;
end;


{ click mode=message: the click runs on the main thread AFTER this command's answer, so a control whose OnClick opens a modal dialog does not block the dispatcher into -32004 (pair with dismiss_dialog).
  HandleClick posts BM_CLICK to a button-class control on a form that is not minimized, and calls this routine for every other case: every other class (TMenuItem, TToolButton, TSpeedButton, TLabel, ...), and a button on a minimized form.
  The queued click is the default click, run later. The app keeps answering while it sits inside ShowModal: CheckSynchronize takes its list and sets SyncList to NIL before it runs it, so the next command goes into a new list, which the modal loop serves (System.Classes.pas, CheckSynchronize; Vcl.Forms.pas, TApplication.WndProc on WM_NULL and TApplication.Idle).
  Known limit: a command queued in the SAME list behind the click starts only after the dialog closes (the for loop of CheckSynchronize), and answers -32004 "has not started yet" meanwhile.
  Inferred, not measured, for a button: a BM_CLICK posted to a button whose form is minimized does not reach OnClick when the button does not hold the focus - the E2E demo started with SW_SHOWMINNOACTIVE, and any customer app sitting minimized.
  Test_Click_ModeMessageOnMinimizedForm cannot show it, because on a minimized form DispatchOneClick calls this routine and posts no BM_CLICK; it proves that the queued click runs once.
  It does reach OnClick when the button already holds the focus of its thread (Footguns.md, section "Mouse messages posted or sent to a VCL control"), so the outcome depends on the focus; ForceQueue does not.
  So for a minimized form the click is queued through TThread.ForceQueue instead (it runs at the app's next CheckSynchronize, which the VCL main loop does on the WM_NULL that WakeMainThread posts).
  The path is resolved again when it runs, because the control may be gone by then; a control that vanished or was disabled meanwhile is skipped with a log line. }
type
  { The route of the default click, in the order ResolveClickRoute tries them (the protected-Click trick is the one TUIAutomationCustomControlProvider.DoInvoke uses in Vcl.UIACtrlProvider.pas):
      crButton       - TButton.Click (public)
      crWinControl   - TWinControlClass(Ctrl).Click, the protected-Click trick
      crControlClick - TControlAccess(Ctrl).Click, a non-windowed control bound to an action
      crMenuItem     - TMenuItem.Click (public), a menu item with an action or an OnClick
      crNotify       - OnClick(Self) through RTTI }
  TClickRoute = (crNone, crButton, crWinControl, crControlClick, crMenuItem, crNotify);


{ The route the default click takes on AComp; crNone when AComp has none (no Click of its own, no action, no OnClick).
  ANotify is set only for crNotify. }
function ResolveClickRoute(AComp: TComponent; OUT ANotify: TNotifyEvent): TClickRoute;
var
  Ctx: TRttiContext;
  RT: TRttiType;
  OnClickProp: TRttiProperty;
  RawValue: TValue;
begin
  ANotify := NIL;
  if AComp is TButton     then EXIT(crButton);
  if AComp is TWinControl then EXIT(crWinControl);
  { A TGraphicControl bound to an action (TSpeedButton, TToolButton): TControl.Click (Vcl.Controls.pas) runs ActionLink.Execute, i.e. TCustomAction.Execute - Update, AutoCheck, TActionList.OnExecute, the targets of a standard action, and OnExecute with the action as Sender.
    Calling the OnClick that TControl.ActionChange copied from OnExecute skips all of that, and an action without OnExecute (TFileExit, TEditCopy) leaves OnClick NIL, so the click would fail with unsupported_action. }
  if (AComp is TControl) and (TControlAccess(AComp).ActionLink <> NIL)
  then EXIT(crControlClick);
  { A TMenuItem is no TControl. TMenuItem.Click (Vcl.Menus.pas) runs FActionLink.Execute(Self) for an action-bound item: Sender is the action, and Action.ActionComponent is the item during the run.
    An app reads ActionComponent to learn which popup menu started the action (its PopupComponent). The copied OnClick(Self) gives Sender = the item and ActionComponent = NIL, and an action without OnExecute leaves OnClick NIL. }
  if AComp is TMenuItem then
    begin
      if (TMenuItem(AComp).Action <> NIL) or Assigned(TMenuItem(AComp).OnClick)
      then EXIT(crMenuItem)
      else EXIT(crNone);
    end;
  { OnClick through RTTI, read from AComp.ClassType, so any component with that property qualifies (TLabel, TImage, TToolButton).
    TValue.AsType<TNotifyEvent> stumbles in some Delphi versions because of generic type inference (TNotifyEvent is a specific method-pointer alias, RTTI gives back a generic "procedure of object").
    So the raw method is read, and reinterpreted as TNotifyEvent: both layouts are (Code, Data: Pointer). }
  Result := crNone;
  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(AComp.ClassType);
    if RT = NIL then EXIT;
    OnClickProp := RT.GetProperty('OnClick');
    if (OnClickProp = NIL) or not OnClickProp.IsReadable then EXIT;
    RawValue := OnClickProp.GetValue(AComp);
    if RawValue.IsEmpty or (RawValue.Kind <> tkMethod) then EXIT;
    TMethod(ANotify) := PMethod(RawValue.GetReferenceToRawData)^;
    if Assigned(ANotify)
    then Result := crNotify;
  finally
    Ctx.Free;
  end;
end;


{ 'click' or 'onclick': the dispatchedVia of the default click. }
function ClickRouteVia(ARoute: TClickRoute): String;
begin
  if ARoute = crNotify
  then Result := 'onclick'
  else Result := 'click';
end;


{ Runs one default click on AComp through ARoute, as ResolveClickRoute found it. }
procedure RunClickRoute(AComp: TComponent; ARoute: TClickRoute; const ANotify: TNotifyEvent);
begin
  case ARoute of
    crButton      : TButton(AComp).Click;
    crWinControl  : TWinControlClass(AComp).Click;
    crControlClick: TControlAccess(AComp).Click;
    crMenuItem    : TMenuItem(AComp).Click;
    crNotify      : ANotify(AComp);
  else
    raise EArgumentException.Create('RunClickRoute:' + AComp.ClassName + ' has no click route');
  end;
end;


procedure QueueDeferredClick(const APath: String);
var
  Path: String;
begin
  Path := APath;
  TThread.ForceQueue(NIL,
    procedure
    var
      Resp: TBridgeResponse;
      Comp: TComponent;
      Enabled: Boolean;
      Route: TClickRoute;
      Notify: TNotifyEvent;
    begin
      if GWorker = NIL then EXIT;   // the bridge stopped meanwhile
      Resp := Default(TBridgeResponse);
      Comp := ResolvePathOrFail(Path, Resp);
      if Comp = NIL then
        begin
          BridgeLogWarn('bridge', 'click mode=message: ' + Path + ' is gone, the queued click is skipped');
          EXIT;
        end;
      if TryGetEnabled(Comp, Enabled) and not Enabled then
        begin
          BridgeLogWarn('bridge', 'click mode=message: ' + Path + ' was disabled meanwhile, the queued click is skipped');
          EXIT;
        end;
      try
        { A check box or radio button toggles only through BN_CLICKED (TCustomCheckBox.Toggle), so it keeps the BM_CLICK, sent synchronously now.
          Not measured on a minimized form.
          Every other class runs the default click, resolved again here because the app may have changed OnClick or the action meanwhile. }
        if (Comp is TButtonControl) and not (Comp is TCustomButton)
        then TWinControl(Comp).Perform(BM_CLICK, 0, 0)
        else
          begin
            Route := ResolveClickRoute(Comp, Notify);
            if Route = crNone then
              begin
                BridgeLogWarn('bridge', 'click mode=message: ' + Path + ' has no click path any more, the queued click is skipped');
                EXIT;
              end;
            RunClickRoute(Comp, Route, Notify);
          end;
      except
        on E: Exception do
          begin
            { The answer said "queued" long ago, so the log is the only place the caller can see this.
              Re-raised: CheckSynchronize gives it to ApplicationHandleException, as the VCL does with an exception in a real click. }
            BridgeLogWarn('bridge', 'click mode=message: the queued click on ' + Path + ' raised ' + E.ClassName + ': ' + E.Message);
            raise;
          end;
      end;
    end);
end;


function HandleClick(const AReq: TBridgeRequest): TBridgeResponse;
const
  MaxClickCount = 1000;   // sane cap; protects the main thread from being pinned by a runaway count.
var
  PathVal, CountVal, ModeVal: TJSONValue;
  Path: String;
  Comp: TComponent;
  Enabled: Boolean;
  Wrap: TJSONObject;
  DispatchedVia, StoppedReason, Mode: String;
  Route: TClickRoute;
  Notify: TNotifyEvent;
  RequestedCount, ClicksDone: Integer;
  Watch: TFreeWatch;

  { Dispatch one click on the route ResolveClickRoute found (Route <> crNone). }
  procedure DispatchOneClick;
  begin
    if Mode = 'message'
    then
      { A button-class control on a form that is not minimized: the BM_CLICK post stays; the BUTTON class proc turns it into WM_LBUTTONDOWN+UP plus BN_CLICKED (learn.microsoft.com, BM_CLICK).
        A posted BM_CLICK can be lost when the button's top-level window is minimized (see QueueDeferredClick), and every other class has no BUTTON window: there the click is queued.
        A failed post (e.g. full message queue) raises EOSError, which the caller's loop reports as stoppedReason. }
      if (Comp is TButtonControl) and not IsIconic(GetAncestor(TButtonControl(Comp).Handle, GA_ROOT))
      then
        begin
          if not PostMessage(TButtonControl(Comp).Handle, BM_CLICK, 0, 0)
          then RaiseLastOSError;
        end
      else QueueDeferredClick(Path)
    else RunClickRoute(Comp, Route, Notify);
  end;

begin
  Assert(GetCurrentThreadId = MainThreadID, 'HandleClick must run on the main thread');
  Result := Default(TBridgeResponse);
  Result.Id := AReq.Id;
  DispatchedVia := '';
  StoppedReason := '';
  ClicksDone := 0;

  if AReq.Args = NIL then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'click requires args.path';
      exit;
    end;
  PathVal := AReq.Args.GetValue('path');
  if not (PathVal is TJSONString) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'click requires args.path (string)';
      exit;
    end;
  Path := TJSONString(PathVal).Value;

  { Optional count: missing -> 1.
    Must be 1..MaxClickCount.
    Anything outside is a validation error (an explicit "negative click count" is more likely a caller bug than a benign zero). }
  RequestedCount := 1;
  CountVal := AReq.Args.GetValue('count');
  if CountVal is TJSONNumber then
    begin
      { TJSONNumber.AsInt is StrToInt(Value) (TJSONNumber.GetAsInt in System.JSON.pas) — it RAISES EConvertError on a fractional (1.5) or out-of-Int32 count, which would surface as ErrInternalError.
        TryStrToInt on the raw number text keeps a malformed count in the ErrInvalidRequest lane where it belongs. }
      if not TryStrToInt(TJSONNumber(CountVal).Value, RequestedCount) then
        begin
          Result.Ok := FALSE;
          Result.ErrorCode := ErrInvalidRequest;
          Result.ErrorMessage := 'click args.count must be an integer 1..' + IntToStr(MaxClickCount) + ' (got ' + TJSONNumber(CountVal).Value + ')';
          exit;
        end;
      if RequestedCount < 1 then
        begin
          Result.Ok := FALSE;
          Result.ErrorCode := ErrInvalidRequest;
          Result.ErrorMessage := 'click args.count must be >= 1 (got ' + IntToStr(RequestedCount) + ')';
          exit;
        end;
      if RequestedCount > MaxClickCount then
        begin
          Result.Ok := FALSE;
          Result.ErrorCode := ErrInvalidRequest;
          Result.ErrorMessage := 'click args.count ' + IntToStr(RequestedCount) + ' exceeds cap ' + IntToStr(MaxClickCount);
          exit;
        end;
    end;

  { Optional mode: absent/'auto' → the automatic dispatch policy below; 'message' → queue the click (QueueDeferredClick: it runs on the main thread AFTER this response has returned — the non-blocking way to press a button whose OnClick opens a modal dialog; pair with dismiss_dialog).
    Validated strictly: a typo'd mode silently falling back to the synchronous path would defeat the caller's no-block intent. }
  Mode := '';
  ModeVal := AReq.Args.GetValue('mode');
  if ModeVal <> NIL then
    begin
      if not (ModeVal is TJSONString) then
        begin
          Result.Ok := FALSE;
          Result.ErrorCode := ErrInvalidRequest;
          Result.ErrorMessage := 'click args.mode must be a string ("auto" or "message")';
          exit;
        end;
      Mode := LowerCase(Trim(TJSONString(ModeVal).Value));
      if Mode = 'auto'
      then Mode := '';
      if (Mode <> '') and (Mode <> 'message') then
        begin
          Result.Ok := FALSE;
          Result.ErrorCode := ErrInvalidRequest;
          Result.ErrorMessage := 'click args.mode must be "auto" or "message" (got "' + TJSONString(ModeVal).Value + '")';
          exit;
        end;
    end;

  Comp := ResolvePathOrFail(Path, Result);
  if Comp = NIL then exit;

  if TryGetEnabled(Comp, Enabled) and not Enabled then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrControlDisabled;
      Result.ErrorMessage := Comp.Name + ' is disabled';
      exit;
    end;

  { Resolved at request time in both modes, so a component with no click path answers -32005 now, instead of "queued" and then nothing.
    The queued click of mode=message resolves the route again when it runs. }
  Route := ResolveClickRoute(Comp, Notify);
  if Route = crNone then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrUnsupportedAction;
      Result.ErrorMessage := Comp.ClassName + ' has no Click method and no OnClick handler';
      exit;
    end;
  if Mode = 'message'
  then DispatchedVia := 'message'
  else DispatchedVia := ClickRouteVia(Route);

  { Re-check Enabled each iteration: a previous OnClick may have disabled the control.
    We honor the single-click promise (don't act on disabled) on every iteration, then return a partial success with stoppedReason='disabled' so the caller can tell.
    An OnClick may also free the control, or the form that owns it.
    Comp then points at freed memory, and the next iteration would read it and click it again (measured: a button freed by its first click got two more clicks).
    Watch learns of the free, and the loop stops with stoppedReason='freed' before Comp is read again.
    The try..except stops the loop when an OnClick raises.
    mode=message note: the posted clicks run only after this response returns, so the re-check can only see changes made by other activity, never by these clicks themselves. }
  Watch := TFreeWatch.Create(Comp);
  try
    while ClicksDone < RequestedCount do
      begin
        if Watch.Freed then
          begin
            StoppedReason := 'freed';
            Break;
          end;
        if TryGetEnabled(Comp, Enabled) and not Enabled then
          begin
            StoppedReason := 'disabled';
            Break;
          end;
        try
          DispatchOneClick;
          Inc(ClicksDone);
        except
          on E: Exception do
            begin
              StoppedReason := 'exception:' + E.ClassName;
              BridgeLogWarn('bridge', 'click loop stopped at iter ' + IntToStr(ClicksDone + 1) + ': ' + E.ClassName + ': ' + E.Message);
              Break;
            end;
        end;
      end;
  finally
    FreeAndNil(Watch);   // its destructor unlinks it from Comp when Comp is still alive
  end;

  Wrap := TJSONObject.Create;
  Wrap.AddPair('dispatchedVia', DispatchedVia);
  Wrap.AddPair('clicksDispatched', TJSONNumber.Create(ClicksDone));
  if StoppedReason <> ''
  then Wrap.AddPair('stoppedReason', StoppedReason);
  Result.Ok := TRUE;
  Result.ResultJson := Wrap;
end;


{ execute_action — fires a TBasicAction.Execute directly.
  Closes the "action with no control" gap (keyboard-shortcut-only actions) and the "many controls share one action" case where click on the control is indirect.
  Verified facts:
    - TBasicAction.Execute (System.Classes.pas) fires OnExecute and returns True iff assigned.
      It does not check Enabled — we must guard here.
    - TBasicAction lives in System.Classes (already in uses transitively).
  Behaviour kept byte-identical with the FMX twin. }
function HandleExecuteAction(const AReq: TBridgeRequest): TBridgeResponse;
var
  PathVal: TJSONValue;
  Path: String;
  Comp: TComponent;
  Enabled: Boolean;
  Executed: Boolean;
  Wrap: TJSONObject;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'HandleExecuteAction must run on the main thread');
  Result := Default(TBridgeResponse);
  Result.Id := AReq.Id;

  if AReq.Args = NIL then
    begin
      Result.Ok := FALSE; Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'execute_action requires args.path';
      exit;
    end;
  PathVal := AReq.Args.GetValue('path');
  if not (PathVal is TJSONString) then
    begin
      Result.Ok := FALSE; Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'execute_action requires args.path (string)';
      exit;
    end;
  Path := TJSONString(PathVal).Value;

  Comp := ResolvePathOrFail(Path, Result);
  if Comp = NIL then exit;

  if not (Comp is TBasicAction) then
    begin
      Result.Ok := FALSE; Result.ErrorCode := ErrUnsupportedAction;
      Result.ErrorMessage := Comp.ClassName + ' is not a TBasicAction - use click for controls';
      exit;
    end;

  if TryGetEnabled(Comp, Enabled) and not Enabled then
    begin
      Result.Ok := FALSE; Result.ErrorCode := ErrControlDisabled;
      Result.ErrorMessage := Comp.Name + ' is disabled';
      exit;
    end;

  { OnExecute that closes the app / frees forms is the same hazard as a click that does so.
    Don't touch Comp after Execute returns. }
  try
    Executed := TBasicAction(Comp).Execute;
  except
    on E: Exception do
      begin
        BridgeLogError('bridge', 'execute_action OnExecute raised: ' + E.ClassName + ': ' + E.Message);
        Result.Ok := FALSE; Result.ErrorCode := ErrInternalError;
        Result.ErrorMessage := 'OnExecute raised ' + E.ClassName + ': ' + E.Message;
        exit;
      end;
  end;

  Wrap := TJSONObject.Create;
  Wrap.AddPair('path', Path);
  Wrap.AddPair('dispatchedVia', 'Execute');
  Wrap.AddPair('executed', TJSONBool.Create(Executed));
  Result.Ok := TRUE;
  Result.ResultJson := Wrap;
end;


function HandleSetText(const AReq: TBridgeRequest): TBridgeResponse;
var
  PathVal, TextVal: TJSONValue;
  Path, Text: String;
  Comp: TComponent;
  Enabled: Boolean;
  ErrCode: Integer;
  Wrap: TJSONObject;
  DataBound: Boolean;
  DataSet, Field: TObject;
  ErrMsg: String;
  Watch: TFreeWatch;
  Freed, EditOk: Boolean;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'HandleSetText must run on the main thread');
  Result := Default(TBridgeResponse);
  Result.Id := AReq.Id;

  if AReq.Args = NIL then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'set_text requires args.path and args.text';
      exit;
    end;
  PathVal := AReq.Args.GetValue('path');
  TextVal := AReq.Args.GetValue('text');
  if not (PathVal is TJSONString) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'set_text requires args.path (string)';
      exit;
    end;
  if not (TextVal is TJSONString) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'set_text requires args.text (string)';
      exit;
    end;
  Path := TJSONString(PathVal).Value;
  Text := TJSONString(TextVal).Value;

  Comp := ResolvePathOrFail(Path, Result);
  if Comp = NIL then exit;
  if TryGetEnabled(Comp, Enabled) and not Enabled then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrControlDisabled;
      Result.ErrorMessage := Comp.Name + ' is disabled';
      exit;
    end;

  { The app's own code runs inside this command (DataSource.Edit fires the dataset events, the Text setter fires OnChange) and may free the control, or the form that owns it.
    Comp then points at freed memory, so Watch is checked before every later read of Comp, as in HandleClick. }
  Watch := TFreeWatch.Create(Comp);
  try
    DataBound := TryResolveDataBinding(Comp, DataSet, Field);
    if DataBound then
      begin
        { Only a writable Text reaches the field: TDBLookupComboBox has a read-only Text, TDBRadioGroup none at all, and the Caption fallback would just relabel the control while the dataset sits in dsEdit. }
        if not HasWritableProperty(Comp, 'Text') then
          begin
            Result.Ok := FALSE;
            Result.ErrorCode := ErrUnsupportedAction;
            Result.ErrorMessage := Comp.ClassName + ' is data-aware but has no writable Text; use click or set_property';
            exit;
          end;
        { Edit BEFORE the write: entering dsEdit fires DataChange, which reloads the control from the field and would overwrite a value written earlier. }
        EditOk := TryDataBoundEdit(Comp, DataSet, Field, ErrMsg);
        if Watch.Freed then
          begin
            Result.Ok := FALSE;
            Result.ErrorCode := ErrNotFound;
            Result.ErrorMessage := Path + ' was freed by the app''s own code while its dataset entered edit mode; the text was not written';
            exit;
          end;
        if not EditOk then
          begin
            Result.Ok := FALSE;
            Result.ErrorCode := ErrUnsupportedAction;
            Result.ErrorMessage := Comp.Name + ': ' + ErrMsg;
            exit;
          end;
      end;

    if not TrySetTextProperty(Comp, Text, ErrCode) then
      begin
        Result.Ok := FALSE;
        Result.ErrorCode := ErrCode;
        if ErrCode = ErrUnsupportedAction
        then Result.ErrorMessage := Comp.ClassName + '.Text/Caption is read-only'
        else Result.ErrorMessage := Comp.ClassName + ' has no writable Text/Caption property';
        exit;
      end;

    Freed := Watch.Freed;
    if DataBound and not Freed
    then DataBoundExit(Comp);
  finally
    FreeAndNil(Watch);   // its destructor unlinks it from Comp when Comp is still alive
  end;

  Wrap := TJSONObject.Create;
  Wrap.AddPair('path', Path);
  Wrap.AddPair('dataBound', TJSONBool.Create(DataBound));
  if Freed
  then Wrap.AddPair('freed', TJSONBool.Create(TRUE));
  Result.Ok := TRUE;
  Result.ResultJson := Wrap;
end;


type
  TCheckListBoxAccess = class(TCheckListBox);   // reaches the protected ClickCheck


{ The checks that set_checked and read_property with args.index share.
  TRUE when AComp is a TCheckListBox and AIndex names one of its items; FALSE with AResp set to the error otherwise. }
function TryGetCheckListItem(AComp: TComponent; const ACmd: String; AIndex: Integer; var AResp: TBridgeResponse; OUT ABox: TCheckListBox): Boolean;
begin
  ABox := NIL;
  AResp.Ok := FALSE;
  if not (AComp is TCheckListBox) then
    begin
      AResp.ErrorCode := ErrUnsupportedAction;
      AResp.ErrorMessage := ACmd + ' args.index works only on a TCheckListBox; ' + AComp.Name + ' is a ' + AComp.ClassName;
      EXIT(FALSE);
    end;
  ABox := TCheckListBox(AComp);
  if (AIndex < 0) or (AIndex >= ABox.Items.Count) then
    begin
      AResp.ErrorCode := ErrInvalidRequest;
      AResp.ErrorMessage := ACmd + ' args.index ' + IntToStr(AIndex) + ' is out of range: ' + AComp.Name + ' has ' + IntToStr(ABox.Items.Count) + ' items (index 0 to ' + IntToStr(ABox.Items.Count - 1) + ')';
      EXIT(FALSE);
    end;
  AResp.Ok := TRUE;
  Result := TRUE;
end;


{ set_checked with args.index: checks or unchecks one item of a TCheckListBox.
  Writing State[i] fires no event (Vcl.CheckLst.pas, TCustomCheckListBox.SetState), so on a real change the bridge then calls the protected ClickCheck, as ToggleClickCheck does after a mouse click: OnClickCheck runs once.
  The same state again changes nothing and fires nothing (changed: false).
  An OnClickCheck that frees the list box: ok with freed: true, as for a plain set_checked. }
procedure SetCheckListItem(AComp: TComponent; const APath: String; AIndex: Integer; AChecked: Boolean; var AResp: TBridgeResponse);
var
  Box: TCheckListBox;
  NewState: TCheckBoxState;
  ItemText: String;
  Changed, Freed: Boolean;
  Watch: TFreeWatch;
  Wrap: TJSONObject;
begin
  if not TryGetCheckListItem(AComp, 'set_checked', AIndex, AResp, Box) then EXIT;
  if Box.Header[AIndex] then
    begin
      AResp.Ok := FALSE;
      AResp.ErrorCode := ErrUnsupportedAction;
      AResp.ErrorMessage := 'item ' + IntToStr(AIndex) + ' of ' + Box.Name + ' is a header, which has no check box';
      EXIT;
    end;
  if not Box.ItemEnabled[AIndex] then
    begin
      AResp.Ok := FALSE;
      AResp.ErrorCode := ErrControlDisabled;
      AResp.ErrorMessage := 'item ' + IntToStr(AIndex) + ' of ' + Box.Name + ' is disabled';
      EXIT;
    end;

  ItemText := Box.Items[AIndex];
  if AChecked
  then NewState := cbChecked
  else NewState := cbUnchecked;
  Changed := Box.State[AIndex] <> NewState;
  Freed := FALSE;
  if Changed then
    begin
      Watch := TFreeWatch.Create(Box);
      try
        Box.State[AIndex] := NewState;
        TCheckListBoxAccess(Box).ClickCheck;
        Freed := Watch.Freed;
      finally
        FreeAndNil(Watch);   // its destructor unlinks it from Box when Box is still alive
      end;
    end;

  Wrap := TJSONObject.Create;
  Wrap.AddPair('path', APath);
  Wrap.AddPair('index', TJSONNumber.Create(AIndex));
  Wrap.AddPair('item', ItemText);
  Wrap.AddPair('checked', TJSONBool.Create(AChecked));
  Wrap.AddPair('changed', TJSONBool.Create(Changed));
  Wrap.AddPair('dataBound', TJSONBool.Create(FALSE));
  if Freed
  then Wrap.AddPair('freed', TJSONBool.Create(TRUE));
  AResp.Ok := TRUE;
  AResp.ResultJson := Wrap;
end;


{ read_property with args.index: only propName Checked (any case), read from one item of a TCheckListBox.
  A grayed item reads false, as TCheckListBox.Checked[i] gives it. }
procedure ReadCheckListItem(AComp: TComponent; const APath, APropName: String; AIndex: Integer; var AResp: TBridgeResponse);
var
  Box: TCheckListBox;
  Wrap: TJSONObject;
begin
  if not SameText(APropName, 'Checked') then
    begin
      AResp.Ok := FALSE;
      AResp.ErrorCode := ErrUnsupportedAction;
      AResp.ErrorMessage := 'read_property args.index works only with propName Checked; got ' + APropName;
      EXIT;
    end;
  if not TryGetCheckListItem(AComp, 'read_property', AIndex, AResp, Box) then EXIT;

  Wrap := TJSONObject.Create;
  Wrap.AddPair('path', APath);
  Wrap.AddPair('propName', 'Checked');
  Wrap.AddPair('index', TJSONNumber.Create(AIndex));
  if Box.Checked[AIndex]
  then Wrap.AddPair('value', 'true')
  else Wrap.AddPair('value', 'false');
  Wrap.AddPair('kind', 'boolean');
  Wrap.AddPair('item', Box.Items[AIndex]);
  Wrap.AddPair('itemCount', TJSONNumber.Create(Box.Items.Count));
  AResp.Ok := TRUE;
  AResp.ResultJson := Wrap;
end;


function HandleSetChecked(const AReq: TBridgeRequest): TBridgeResponse;
var
  HasIndex: Boolean;
  Index: Integer;
  ArgError: String;
  PathVal, CheckedVal: TJSONValue;
  Path: String;
  Checked: Boolean;
  Comp: TComponent;
  Enabled: Boolean;
  ErrCode: Integer;
  Wrap: TJSONObject;
  DataBound, Current: Boolean;
  DataSet, Field: TObject;
  Attempts: Integer;
  Watch: TFreeWatch;
  Freed: Boolean;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'HandleSetChecked must run on the main thread');
  Result := Default(TBridgeResponse);
  Result.Id := AReq.Id;

  if AReq.Args = NIL then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'set_checked requires args.path and args.checked';
      exit;
    end;
  PathVal := AReq.Args.GetValue('path');
  CheckedVal := AReq.Args.GetValue('checked');
  if not (PathVal is TJSONString) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'set_checked requires args.path (string)';
      exit;
    end;
  if not (CheckedVal is TJSONBool) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'set_checked requires args.checked (boolean)';
      exit;
    end;
  if not TryParseItemIndexArg(AReq.Args, 'set_checked', HasIndex, Index, ArgError) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := ArgError;
      exit;
    end;
  Path := TJSONString(PathVal).Value;
  Checked := TJSONBool(CheckedVal).AsBoolean;

  Comp := ResolvePathOrFail(Path, Result);
  if Comp = NIL then exit;
  if TryGetEnabled(Comp, Enabled) and not Enabled then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrControlDisabled;
      Result.ErrorMessage := Comp.Name + ' is disabled';
      exit;
    end;
  if HasIndex then
    begin
      SetCheckListItem(Comp, Path, Index, Checked, Result);
      exit;
    end;

  { The click below fires OnClick, a direct Checked write fires it too, and either may free the control or its form.
    Watch is checked before every later read of Comp, as in HandleClick. }
  Watch := TFreeWatch.Create(Comp);
  try
    DataBound := TryResolveDataBinding(Comp, DataSet, Field);
    if DataBound
    then
      begin
        { TDBCheckBox writes to its DataLink only from Toggle (protected), which the VCL reaches via BN_CLICKED.
          A direct Checked write would never mark the link modified and CMExit would then skip the field update.
          So toggle through BM_CLICK (Perform = synchronous); Toggle runs DataLink.Edit itself, so no Edit up front.
          Then re-read: Toggle is a no-op when the link refuses Edit (ReadOnly, AutoEdit = FALSE), and with AllowGrayed a NULL field needs a second step (unchecked -> grayed -> checked).
          A control freed by its click is not read again: the click happened, the final Checked cannot be confirmed. }
        if not (Comp is TWinControl) or not TryGetCheckedProperty(Comp, Current) then
          begin
            Result.Ok := FALSE;
            Result.ErrorCode := ErrUnsupportedAction;
            Result.ErrorMessage := Comp.ClassName + ' is data-aware but not a windowed control with Checked';
            exit;
          end;
        TWinControl(Comp).HandleNeeded;
        Attempts := 0;
        while (Current <> Checked) and (Attempts < 2) and not Watch.Freed do
          begin
            TWinControl(Comp).Perform(BM_CLICK, 0, 0);
            Inc(Attempts);
            if not Watch.Freed
            then TryGetCheckedProperty(Comp, Current);
          end;
        Freed := Watch.Freed;
        if not Freed then
          begin
            if Current <> Checked then
              begin
                Result.Ok := FALSE;
                Result.ErrorCode := ErrUnsupportedAction;
                Result.ErrorMessage := Comp.Name + ': Checked did not change (data link refused Edit: ReadOnly field/control or DataSource.AutoEdit = FALSE)';
                exit;
              end;
            DataBoundExit(Comp);
          end;
      end
    else
      begin
        if not TrySetCheckedProperty(Comp, Checked, ErrCode) then
          begin
            Result.Ok := FALSE;
            Result.ErrorCode := ErrCode;
            if ErrCode = ErrUnsupportedAction
            then Result.ErrorMessage := Comp.ClassName + '.Checked is read-only'
            else Result.ErrorMessage := Comp.ClassName + ' has no Checked property';
            exit;
          end;
        Freed := Watch.Freed;
      end;
  finally
    FreeAndNil(Watch);   // its destructor unlinks it from Comp when Comp is still alive
  end;

  Wrap := TJSONObject.Create;
  Wrap.AddPair('path', Path);
  Wrap.AddPair('checked', TJSONBool.Create(Checked));
  Wrap.AddPair('dataBound', TJSONBool.Create(DataBound));
  if Freed
  then Wrap.AddPair('freed', TJSONBool.Create(TRUE));
  Result.Ok := TRUE;
  Result.ResultJson := Wrap;
end;


function TryReadGenericProperty(AInstance: TObject; const APropName: String; OUT AValue, AKind, AUnit: String; OUT AErrCode: Integer; OUT AErrMsg: String; OUT AFailedInstance: TObject): Boolean; forward;

function HandleSetProperty(const AReq: TBridgeRequest): TBridgeResponse;
var
  PathVal, NameVal, ValueVal: TJSONValue;
  Path, PropName, StrValue: String;
  Comp: TComponent;
  Enabled: Boolean;
  ErrCode: Integer;
  ErrMsg: String;
  Wrap: TJSONObject;
  FailedInstance: TObject;
  Elided: Boolean;
  DotPos: Integer;
  HasOld: Boolean;
  OldValue, OldKind, OldUnit: String;
  Watch: TFreeWatch;
  Written, Freed: Boolean;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'HandleSetProperty must run on the main thread');
  Result := Default(TBridgeResponse);
  Result.Id := AReq.Id;

  if AReq.Args = NIL then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'set_property requires args.path, args.propName, args.value';
      exit;
    end;
  PathVal  := AReq.Args.GetValue('path');
  NameVal  := AReq.Args.GetValue('propName');
  ValueVal := AReq.Args.GetValue('value');
  if not (PathVal is TJSONString) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'set_property requires args.path (string)';
      exit;
    end;
  if not (NameVal is TJSONString) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'set_property requires args.propName (string)';
      exit;
    end;
  if not (ValueVal is TJSONString) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'set_property requires args.value (string — bridge coerces to property type)';
      exit;
    end;
  Path     := TJSONString(PathVal).Value;
  PropName := TJSONString(NameVal).Value;
  StrValue := TJSONString(ValueVal).Value;

  Comp := ResolvePathOrFail(Path, Result);
  if Comp = NIL then exit;
  { A disabled control refuses every property (-32003) except 'Enabled' itself (exact name, any case, no dotted path; TRUE and FALSE).
    Without that exception a control disabled through set_property could never be enabled again by any tool (Gabriel, 2026-10-07).
    click, set_text and set_checked keep their own disabled check. }
  if TryGetEnabled(Comp, Enabled) and not Enabled and not SameText(PropName, 'Enabled') then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrControlDisabled;
      Result.ErrorMessage := Comp.Name + ' is disabled';
      exit;
    end;

  { The value before the write, for the answer's 'oldValue'. A failed read (write-only property) only leaves the field out.
    TrySetGenericProperty resets ErrCode, ErrMsg and FailedInstance first, so the read may use them. }
  HasOld := TryReadGenericProperty(Comp, PropName, OldValue, OldKind, OldUnit, ErrCode, ErrMsg, FailedInstance);

  { The setter may run the app's own code (OnChange, a custom setter) that frees the control or its form; Watch tells, and the Parent<X> flip below then never touches the freed memory.
    A FALSE return of TrySetGenericProperty happens before any SetValue, so the failure branch reads a live Comp. }
  Watch := TFreeWatch.Create(Comp);
  try
    Written := TrySetGenericProperty(Comp, PropName, StrValue, ErrCode, ErrMsg, FailedInstance, Elided);
    Freed := Watch.Freed;
  finally
    FreeAndNil(Watch);   // its destructor unlinks it from Comp when Comp is still alive
  end;

  if not Written then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrCode;
      Result.ErrorMessage := ErrMsg;
      { Self-correction: only enumerate available props for the "missing" path.
        For read-only or type-mismatch failures the prop name was right, so the list would just be noise.
        Attached to error.data per JSON-RPC convention.
        For a dotted propName whose INNER name was the typo, FailedInstance is the inner TPersistent — listing its writables gives the AI the right surface. }
      if ErrCode = ErrRttiPropertyMissing then
        begin
          Result.ErrorData := TJSONObject.Create;
          if FailedInstance = NIL
          then FailedInstance := Comp;
          try
            Result.ErrorData.AddPair('availableProperties', ListWritableProperties(FailedInstance));
          except
            { OOM-class guard: a raise out of the lister must not orphan the just-built ErrorData — the worker's catch sees only the exception, never this record. }
            FreeAndNil(Result.ErrorData);
            raise;
          end;
        end;
      exit;
    end;

  { Success — written or elided.
    Now flip the matching Parent<X> (ParentFont/ParentColor/...) so the control owns the property from here on.
    Keyed by the FIRST segment: 'Font.Size' flips ParentFont on Comp (the inner TFont has no Parent<X> of its own).
    On failure the flip is skipped on purpose: a rejected value must not detach the control from parent inheritance.
    Value-changing writes are auto-flipped by the VCL itself already — this call matters for the ELIDED resend, where SetValue is skipped and the VCL auto-flip never runs.
    See TurnOffParentInheritFor's header comment. }
  if not Freed then
    begin
      DotPos := Pos('.', PropName);
      if DotPos > 0
      then TurnOffParentInheritFor(Comp, Copy(PropName, 1, DotPos - 1))
      else TurnOffParentInheritFor(Comp, PropName);
    end;

  Wrap := TJSONObject.Create;
  Wrap.AddPair('path', Path);
  Wrap.AddPair('propName', PropName);
  Wrap.AddPair('value', StrValue);
  { Write-side elision: TRUE when the live value already equalled the coerced new value and the bridge skipped Prop.SetValue (so OnChange did not fire).
    The AI can use this to know whether a follow-up validation read is still needed, or to detect "I keep sending the same value, must be a logic bug". }
  Wrap.AddPair('elided', TJSONBool.Create(Elided));
  if HasOld
  then Wrap.AddPair('oldValue', OldValue);
  if Freed
  then Wrap.AddPair('freed', TJSONBool.Create(TRUE));
  Result.Ok := TRUE;
  Result.ResultJson := Wrap;
end;


{ Find a form by name (case-insensitive).
  Returns NIL if no match.
  Empty name = the main form (Application.MainForm) if set, else Screen.Forms[0]. }
function FindFormByName(const AFormName: String): TCustomForm;
var
  i: Integer;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'FindFormByName: VCL touched off the main thread');
  Result := NIL;
  if AFormName = '' then
    begin
      if Application.MainForm <> NIL
      then Result := Application.MainForm
      else
        if Screen.FormCount > 0
        then Result := Screen.Forms[0];
      exit;
    end;
  for i := 0 to Screen.FormCount - 1 do
    if SameText(Screen.Forms[i].Name, AFormName) then exit(Screen.Forms[i]);
end;


{ The rectangle that screenshot args.path captures.
  AForm: the top-level form that shows AComp - for a re-parented control, that is not the form that owns it.
  ARect: AComp's bounds in AForm's client coordinates, clipped to the client area of every window it sits in.
  GetFormImage paints the client area at (0,0), so ARect addresses its bitmap directly.
  FALSE, with AError set, when AComp cannot be captured: not a control, not on a form, Visible = FALSE on it or on a parent (TWinControl.PaintTo skips such a control and its children), zero size, or no part of it inside the client area. }
function TryGetCaptureRect(AComp: TComponent; OUT AForm: TCustomForm; OUT ARect: TRect; OUT AError: String): Boolean;
var
  Ctrl, Top: TControl;
  Anc: TWinControl;
  R, ClipR: TRect;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TryGetCaptureRect: VCL touched off the main thread');
  Result := FALSE;
  AForm  := NIL;
  ARect  := Default(TRect);
  AError := '';
  if not (AComp is TControl) then
    begin
      AError := ReferenceFor(AComp) + ' (' + AComp.ClassName + ') is not a visual control';
      EXIT;
    end;
  Ctrl := TControl(AComp);

  Top := Ctrl;
  while Top.Parent <> NIL do
    begin
      if not Top.Visible then
        begin
          AError := ReferenceFor(Ctrl) + ' is not showing: Visible is FALSE on ' + ReferenceFor(Top);
          EXIT;
        end;
      Top := Top.Parent;
    end;
  if not (Top is TCustomForm) then
    begin
      AError := ReferenceFor(Ctrl) + ' is not placed on a form';
      EXIT;
    end;
  AForm := TCustomForm(Top);

  ARect := Rect(0, 0, AForm.ClientWidth, AForm.ClientHeight);
  if Ctrl <> AForm then
    begin
      if (Ctrl.Width <= 0) or (Ctrl.Height <= 0) then
        begin
          AError := ReferenceFor(Ctrl) + ' has zero size (' + IntToStr(Ctrl.Width) + ' x ' + IntToStr(Ctrl.Height) + ')';
          EXIT;
        end;
      R := Ctrl.BoundsRect;                                  // in the parent's client coordinates
      MapWindowPoints(Ctrl.Parent.Handle, AForm.Handle, R, 2);
      ARect.Intersect(R);
      Anc := Ctrl.Parent;
      while Anc <> AForm do
        begin
          Winapi.Windows.GetClientRect(Anc.Handle, ClipR);
          MapWindowPoints(Anc.Handle, AForm.Handle, ClipR, 2);
          ARect.Intersect(ClipR);
          Anc := Anc.Parent;
        end;
    end;
  if ARect.IsEmpty then
    begin
      AError := ReferenceFor(Ctrl) + ' has no part inside the client area of ' + AForm.Name;
      EXIT;
    end;
  Result := TRUE;
end;


// A new 24-bit bitmap holding ARect of ASource. The caller frees it.
function CropBitmap(ASource: TBitmap; const ARect: TRect): TBitmap;
begin
  Result := TBitmap.Create;
  try
    Result.PixelFormat := pf24bit;
    Result.SetSize(ARect.Width, ARect.Height);
    Result.Canvas.Lock;
    ASource.Canvas.Lock;
    try
      if not BitBlt(Result.Canvas.Handle, 0, 0, ARect.Width, ARect.Height, ASource.Canvas.Handle, ARect.Left, ARect.Top, SRCCOPY)
      then RaiseLastOSError;
    finally
      ASource.Canvas.Unlock;
      Result.Canvas.Unlock;
    end;
  except
    FreeAndNil(Result);
    raise;
  end;
end;


{ A new 24-bit bitmap of ASource stretched to AWidth x AHeight.
  The caller frees it.
  HALFTONE, not the STRETCH_DELETESCANS that TBitmap.Draw (Vcl.Graphics.pas) uses for a true-colour target, so small text stays readable; the brush origin is set after it, as TBitmap.Draw does. }
function ScaleBitmap(ASource: TBitmap; AWidth, AHeight: Integer): TBitmap;
begin
  Result := TBitmap.Create;
  try
    Result.PixelFormat := pf24bit;
    Result.SetSize(AWidth, AHeight);
    Result.Canvas.Lock;
    ASource.Canvas.Lock;
    try
      SetStretchBltMode(Result.Canvas.Handle, HALFTONE);
      SetBrushOrgEx(Result.Canvas.Handle, 0, 0, NIL);
      if not StretchBlt(Result.Canvas.Handle, 0, 0, AWidth, AHeight, ASource.Canvas.Handle, 0, 0, ASource.Width, ASource.Height, SRCCOPY)
      then RaiseLastOSError;
    finally
      ASource.Canvas.Unlock;
      Result.Canvas.Unlock;
    end;
  except
    FreeAndNil(Result);
    raise;
  end;
end;


{ GetFormImage for a minimized form, without restoring, showing or activating it.
  The caller frees the result.
  While the window is iconic, TCustomForm.WMPaint (Vcl.Forms.pas) draws only the icon, so GetFormImage gets the controls that have a window but none of the form's own paint: no TLabel, TSpeedButton, TImage or TShape placed on the form, no OnPaint.
  This does what GetFormImage and TWinControl.PaintTo (Vcl.Controls.pas) do, except that the form's own paint runs through PaintHandler, which is where the WM_PAINT that PaintTo sends ends up on a form that is not minimized (TWinControl.WMPaint): PaintWindow (Paint, OnPaint), then PaintControls (the controls without a window).
  No border step: for a form with WS_BORDER and no WS_EX_CLIENTEDGE, GetFormImage paints at offset -1 and PaintTo draws a 1-pixel edge, then moves the origin back by 1 (DrawEdge with BF_ADJUST), so the client area lands at (0,0) and the edge lies outside the client-size bitmap.
  ClientWidth/ClientHeight of a minimized form are its restored size (TCustomForm.GetClientRect); Win32 GetClientRect answers 0 x 0 (measured on Windows 11). }
function GetMinimizedFormImage(AForm: TCustomForm): TBitmap;
var
  DC: HDC;
  PaintMsg: TWMPaint;
  i: Integer;
  Child: TWinControl;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'GetMinimizedFormImage: VCL touched off the main thread');
  Result := TBitmap.Create;
  try
    Result.Width  := AForm.ClientWidth;
    Result.Height := AForm.ClientHeight;
    Result.Canvas.Brush := AForm.Brush;
    Result.Canvas.FillRect(AForm.ClientRect);
    Result.Canvas.Lock;
    try
      DC := Result.Canvas.Handle;
      AForm.ControlState := AForm.ControlState + [csPaintCopy];   // as PaintTo sets it
      try
        AForm.Perform(WM_ERASEBKGND, DC, 0);
        PaintMsg := Default(TWMPaint);
        PaintMsg.Msg := WM_PAINT;
        PaintMsg.DC  := DC;
        TWinControlClass(AForm).PaintHandler(PaintMsg);
        // The windowed children on top, in the order PaintTo paints them (Controls[] lists them after the graphic controls, in their own order)
        for i := 0 to AForm.ControlCount - 1 do
          if (AForm.Controls[i] is TWinControl) and AForm.Controls[i].Visible then
            begin
              Child := TWinControl(AForm.Controls[i]);
              Child.PaintTo(DC, Child.Left, Child.Top);
            end;
      finally
        AForm.ControlState := AForm.ControlState - [csPaintCopy];
      end;
    finally
      Result.Canvas.Unlock;
    end;
  except
    FreeAndNil(Result);
    raise;
  end;
end;


{ TRUE for the controls that RepaintNativeControls paints again: TLinkLabel and TComboBoxEx, and their descendants.
  TCustomComboBoxEx is matched by class name, so the bridge does not link Vcl.ComCtrls into every app that uses it. }
function NeedsNativeRepaint(AControl: TWinControl): Boolean;
var
  Cls: TClass;
begin
  if AControl is TCustomLinkLabel then EXIT(TRUE);
  Cls := AControl.ClassType;
  while Cls <> NIL do
    begin
      if Cls.ClassNameIs('TCustomComboBoxEx') then EXIT(TRUE);
      Cls := Cls.ClassParent;
    end;
  Result := FALSE;
end;


{ The recursive part of RepaintNativeControls: the windowed children of AParent.
  AClip: the client area of AParent and of all its parents, in AForm's client coordinates (= ABmp's coordinates). }
procedure RepaintNativeControlsIn(AForm: TCustomForm; AParent: TWinControl; DC: HDC; const AClip: TRect);
var
  i, SaveIndex: Integer;
  Ctrl: TWinControl;
  R, ClipR: TRect;
begin
  for i := 0 to AParent.ControlCount - 1 do
    if (AParent.Controls[i] is TWinControl) and AParent.Controls[i].Visible then
      begin
        Ctrl := TWinControl(AParent.Controls[i]);
        if not Ctrl.HandleAllocated then Continue;   // no window: nothing native to print, and no window below it either

        R := Ctrl.BoundsRect;                          // where PaintTo paints it: Left/Top in the parent's client area
        MapWindowPoints(AParent.Handle, AForm.Handle, R, 2);
        ClipR := R;
        ClipR.Intersect(AClip);

        if NeedsNativeRepaint(Ctrl) then
          begin
            if ClipR.IsEmpty then Continue;
            SaveIndex := SaveDC(DC);
            try
              IntersectClipRect(DC, ClipR.Left, ClipR.Top, ClipR.Right, ClipR.Bottom);
              SetViewportOrgEx(DC, R.Left, R.Top, NIL);
              SendMessage(Ctrl.Handle, WM_PRINT, WPARAM(DC), PRF_CLIENT or PRF_ERASEBKGND or PRF_CHILDREN or PRF_NONCLIENT);
            finally
              RestoreDC(DC, SaveIndex);
            end;
            Continue;   // PRF_CHILDREN printed the windows below it too
          end;

        { A VCL control inside a native edit (the TSpinButton of a TSpinEdit, Vcl.Samples.Spin.pas): painted again with PaintTo, now with the clip of its parents only.
          The EDIT's WM_PAINT leaves the DC clipped to about its text area, and TWinControl.PaintTo paints the edit's children right after it, with no SaveDC between.
          TSpinEdit.SetEditRect makes that area end left of the button, so the arrows came out clipped away (measured on an 80 x 24 TSpinEdit: clip box 0,0-80,24 before the EDIT's WM_PAINT, 0,1-61,20 after; the button lies at x 60-75). }
        if (AParent is TCustomEdit) and not ClipR.IsEmpty then
          begin
            SaveIndex := SaveDC(DC);
            try
              IntersectClipRect(DC, ClipR.Left, ClipR.Top, ClipR.Right, ClipR.Bottom);
              Ctrl.PaintTo(DC, R.Left, R.Top);
            finally
              RestoreDC(DC, SaveIndex);
            end;
          end;

        if Ctrl.ControlCount > 0 then
          begin
            Winapi.Windows.GetClientRect(Ctrl.Handle, ClipR);
            MapWindowPoints(Ctrl.Handle, AForm.Handle, ClipR, 2);
            ClipR.Intersect(AClip);
            if not ClipR.IsEmpty
            then RepaintNativeControlsIn(AForm, Ctrl, DC, ClipR);
          end;
      end;
end;


{ Paints every TLinkLabel and TComboBoxEx of AForm again, over ABmp, with WM_PRINT, and every VCL control inside a native edit (the arrows of a TSpinEdit) with PaintTo.
  ABmp is AForm's client area at (0,0), as GetFormImage and GetMinimizedFormImage return it.
  Why: all three come out blank in those captures; why for the edit's child: the comment in RepaintNativeControlsIn.
  TWinControl.PaintTo (Vcl.Controls.pas) sends each control WM_ERASEBKGND and WM_PAINT with the bitmap's DC, then recurses only into the VCL's own FWinControls list.
  SysLink (TLinkLabel) ignores the DC of that WM_PAINT.
  ComboBoxEx32 (TComboBoxEx) keeps its picture in a native ComboBox child window that the VCL does not know (ControlCount = 0), so PaintTo never reaches it.
  WM_PRINT with PRF_CHILDREN does: DefWindowProc then sends "each visible child window a WM_PRINT message" (https://learn.microsoft.com/en-us/windows/win32/gdi/wm-print).
  THotKey is left out on purpose: WM_PRINT does not draw its text either, and under a VCL style it would overwrite the correct styled image with an empty box.
  The walk follows PaintTo's rule: a control whose Visible, or a parent's Visible, is FALSE is skipped; so is one without a window.
  Each repaint is clipped to the client area of every parent, so a control partly scrolled out of a TScrollBox does not paint over its neighbours.
  The outer clip is the bitmap, not Win32 GetClientRect of the form, which answers 0 x 0 while the form is minimized. }
procedure RepaintNativeControls(AForm: TCustomForm; ABmp: TBitmap);
begin
  Assert(GetCurrentThreadId = MainThreadID, 'RepaintNativeControls: VCL touched off the main thread');
  if not AForm.HandleAllocated then EXIT;   // then no child has a window either
  ABmp.Canvas.Lock;
  try
    RepaintNativeControlsIn(AForm, AForm, ABmp.Canvas.Handle, Rect(0, 0, ABmp.Width, ABmp.Height));
  finally
    ABmp.Canvas.Unlock;
  end;
end;


{ Optional args: form (ignored when path is given), path (crop to that control), maxWidth (scale down to that width).
  Every image comes from Form.GetFormImage, or from GetMinimizedFormImage when the form is minimized: the controls paint themselves into a memory bitmap (TWinControl.PaintTo), so the crop shows the control even where another window covers it on screen.
  RepaintNativeControls then draws the controls that this paint leaves blank. }
function HandleScreenshot(const AReq: TBridgeRequest): TBridgeResponse;
var
  FormVal: TJSONValue;
  FormName, Path, ErrMsg: String;
  MaxWidth, NewW, NewH, ImgW, ImgH: Integer;
  Form: TCustomForm;
  Comp: TComponent;
  CropRect: TRect;
  IsScaled: Boolean;
  Bmp, Tmp: TBitmap;
  Png: TPngImage;
  Stream: TMemoryStream;
  Base64: String;
  Wrap: TJSONObject;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'HandleScreenshot must run on the main thread');
  Result := Default(TBridgeResponse);
  Result.Id := AReq.Id;
  FormName := '';
  if AReq.Args <> NIL then
    begin
      FormVal := AReq.Args.GetValue('form');
      if FormVal is TJSONString
      then FormName := TJSONString(FormVal).Value;
    end;
  if not TryParseScreenshotArgs(AReq.Args, Path, MaxWidth, ErrMsg) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := ErrMsg;
      exit;
    end;

  { # What to capture }
  CropRect := Default(TRect);
  if Path <> ''
  then
    begin
      Comp := ResolvePathOrFail(Path, Result);
      if Comp = NIL then exit;
      if not TryGetCaptureRect(Comp, Form, CropRect, ErrMsg) then
        begin
          Result.Ok := FALSE;
          Result.ErrorCode := ErrUnsupportedAction;
          Result.ErrorMessage := 'cannot capture ' + Path + ': ' + ErrMsg;
          exit;
        end;
    end
  else
    begin
      Form := FindFormByName(FormName);
      if Form = NIL then
        begin
          Result.Ok := FALSE;
          Result.ErrorCode := ErrNotFound;
          if FormName = ''
          then Result.ErrorMessage := 'no main form available'
          else Result.ErrorMessage := 'no form named ' + FormName;
          exit;
        end;
    end;

  { # Capture, crop, scale, encode }
  if Form.HandleAllocated and IsIconic(Form.Handle)
  then Bmp := GetMinimizedFormImage(Form)
  else Bmp := Form.GetFormImage;
  try
    RepaintNativeControls(Form, Bmp);
    // A path that names the form itself keeps the uncropped bitmap.
    if (Path <> '') and ((CropRect.Left <> 0) or (CropRect.Top <> 0) or (CropRect.Width <> Bmp.Width) or (CropRect.Height <> Bmp.Height)) then
      begin
        Tmp := CropBitmap(Bmp, CropRect);
        FreeAndNil(Bmp);
        Bmp := Tmp;
      end;
    IsScaled := ScreenshotScaledSize(Bmp.Width, Bmp.Height, MaxWidth, NewW, NewH);
    if IsScaled then
      begin
        Tmp := ScaleBitmap(Bmp, NewW, NewH);
        FreeAndNil(Bmp);
        Bmp := Tmp;
      end;
    ImgW := Bmp.Width;
    ImgH := Bmp.Height;

    Png := TPngImage.Create;
    try
      Png.Assign(Bmp);
      Stream := TMemoryStream.Create;
      try
        Png.SaveToStream(Stream);
        Stream.Position := 0;
        Base64 := TNetEncoding.Base64.EncodeBytesToString(Stream.Memory, Stream.Size);
      finally
        FreeAndNil(Stream);
      end;
    finally
      FreeAndNil(Png);
    end;
  finally
    FreeAndNil(Bmp);
  end;

  Wrap := TJSONObject.Create;
  Wrap.AddPair('form', Form.Name);
  if Path <> ''
  then Wrap.AddPair('path', Path);
  Wrap.AddPair('width', TJSONNumber.Create(ImgW));      // the image size; without path and maxWidth that is the client size, as before
  Wrap.AddPair('height', TJSONNumber.Create(ImgH));
  Wrap.AddPair('scaled', TJSONBool.Create(IsScaled));
  Wrap.AddPair('encoding', 'base64');
  Wrap.AddPair('format', 'png');
  Wrap.AddPair('image', Base64);
  Result.Ok := TRUE;
  Result.ResultJson := Wrap;
end;


{ Build a JSON array of READABLE property names available on AInstance (parallel to ListWritableProperties but with IsReadable filter).
  Used by HandleReadProperty when the requested PropName is unknown so the AI gets a recovery hint covering the read surface — which is a strict superset of the write surface for any realistic control.
  Each entry carries kind + currentValue (when the getter succeeds), so one round-trip surfaces the entire readable state. }
function ListReadableProperties(AInstance: TObject): TJSONArray;
var
  Ctx: TRttiContext;
  RT: TRttiType;
  Prop: TRttiProperty;
  Node: TJSONObject;
  KindName: String;
  CurStr: String;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'ListReadableProperties: VCL touched off the main thread');
  Result := TJSONArray.Create;
  try
    Ctx := TRttiContext.Create;
    try
      RT := Ctx.GetType(AInstance.ClassType);
      if RT = NIL then exit;
      for Prop in RT.GetProperties do
        begin
          if not Prop.IsReadable then Continue;
          { Same kind filter as ListWritableProperties, plus events (tkMethod, kind 'event', which read_property can read) — surfacing variants / interfaces sets the AI up to fail again on the retry. }
          case Prop.PropertyType.TypeKind of
            tkString, tkLString, tkWString, tkUString: KindName := 'string';
            tkInteger:
              if Prop.PropertyType.Handle = TypeInfo(TAlphaColor)
              then KindName := 'alphacolor'
              else
                if Prop.PropertyType.Handle = TypeInfo(TColor)
                then KindName := 'color'
                else KindName := 'integer';
            tkInt64:                                    KindName := 'int64';
            tkEnumeration:
              { The ByteBool/WordBool/LongBool family reads back as 'True'/'False' through GetEnumName (System.TypInfo.pas) and set_property takes it as a boolean, so tag it 'boolean' — 'enum' would send the AI hunting for enum identifiers this family does not have. }
              if (Prop.PropertyType.Handle = TypeInfo(Boolean)) or IsBoolFamilyType(Prop.PropertyType.Handle)
              then KindName := 'boolean'
              else KindName := 'enum';
            tkSet:                                      KindName := 'set';
            tkFloat:                                    KindName := 'float';
            tkClass:                                    KindName := 'class';
            tkMethod:                                   KindName := 'event';
          else
            Continue;
          end;
          Node := TJSONObject.Create;
          try
            Node.AddPair('name', Prop.Name);
            Node.AddPair('kind', KindName);
            if Prop.PropertyType.TypeKind <> tkClass
            then
              if TryReadPropertyAsString(AInstance, Prop, CurStr)
              and ((CurStr <> '') or (Prop.PropertyType.TypeKind <> tkMethod))   // an event with no handler gets no currentValue: a control has ~20 events, most unassigned
              then Node.AddPair('currentValue', CurStr);
            Result.AddElement(Node);   // ownership moves to Result
          except
            FreeAndNil(Node);
            raise;
          end;
        end;
    finally
      Ctx.Free;
    end;
  except
    FreeAndNil(Result);   // same OOM-class guard as ListWritableProperties
    raise;
  end;
end;


{ Resolve a (possibly dotted, max one level) property name on AInstance and read it.
  Returns FALSE with structured AErrCode/AErrMsg on failure; AFailedInstance is set to the object the lookup was performed against on ErrRttiPropertyMissing so the caller can attach a correct availableProperties payload (matters for dotted names where the inner is the typo).
  Mirrors the dotted-resolve branch of TrySetGenericProperty.
  AUnit is set only for an event (kind 'event'): the unit of the handler's class, '' when unknown. }
function TryReadGenericProperty(AInstance: TObject; const APropName: String;
                                OUT AValue, AKind, AUnit: String;
                                OUT AErrCode: Integer; OUT AErrMsg: String;
                                OUT AFailedInstance: TObject): Boolean;
var
  Ctx: TRttiContext;
  RT: TRttiType;
  Prop: TRttiProperty;
  Inner: TObject;
  DotPos: Integer;
  OuterName, InnerName: String;
  EventValue: TValue;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'TryReadGenericProperty: VCL touched off the main thread');
  Result := FALSE;
  AValue := '';
  AKind := '';
  AUnit := '';
  AErrCode := ErrRttiPropertyMissing;
  AErrMsg := '';
  AFailedInstance := AInstance;

  DotPos := Pos('.', APropName);
  if DotPos > 0 then
    begin
      OuterName := Copy(APropName, 1, DotPos - 1);
      InnerName := Copy(APropName, DotPos + 1, MaxInt);
      if Pos('.', InnerName) > 0 then
        begin
          AErrCode := ErrUnsupportedAction;
          AErrMsg := 'read_property supports at most one level of nesting; got "' + APropName + '"';
          exit;
        end;
      if (OuterName = '') or (InnerName = '') then
        begin
          AErrCode := ErrUnsupportedAction;
          AErrMsg := 'invalid dotted propName "' + APropName + '"';
          exit;
        end;
      Ctx := TRttiContext.Create;
      try
        RT := Ctx.GetType(AInstance.ClassType);
        if RT = NIL then
          begin
            AErrMsg := AInstance.ClassName + ' has no RTTI';
            exit;
          end;
        Prop := RT.GetProperty(OuterName);
        if Prop = NIL then
          begin
            AErrMsg := AInstance.ClassName + ' has no published property "' + OuterName + '"';
            exit;
          end;
        if Prop.PropertyType.TypeKind <> tkClass then
          begin
            AErrCode := ErrUnsupportedAction;
            AErrMsg := AInstance.ClassName + '.' + OuterName + ' is not a class-typed property (dotted propName requires tkClass outer)';
            exit;
          end;
        if not Prop.IsReadable then
          begin
            AErrCode := ErrUnsupportedAction;
            AErrMsg := AInstance.ClassName + '.' + OuterName + ' is not readable';
            exit;
          end;
        try
          Inner := Prop.GetValue(AInstance).AsObject;
        except
          on E: Exception do
            begin
              AErrCode := ErrUnsupportedAction;
              AErrMsg := AInstance.ClassName + '.' + OuterName + ' getter raised ' + E.ClassName;
              exit;
            end;
        end;
        if Inner = NIL then
          begin
            AErrCode := ErrUnsupportedAction;
            AErrMsg := AInstance.ClassName + '.' + OuterName + ' is nil';
            exit;
          end;
      finally
        Ctx.Free;
      end;
      exit(TryReadGenericProperty(Inner, InnerName, AValue, AKind, AUnit, AErrCode, AErrMsg, AFailedInstance));
    end;

  Ctx := TRttiContext.Create;
  try
    RT := Ctx.GetType(AInstance.ClassType);
    if RT = NIL then
      begin
        AErrMsg := AInstance.ClassName + ' has no RTTI';
        exit;
      end;
    Prop := RT.GetProperty(APropName);
    if Prop = NIL then
      begin
        AErrMsg := AInstance.ClassName + ' has no published property "' + APropName + '"';
        exit;
      end;
    if not Prop.IsReadable then
      begin
        AErrCode := ErrUnsupportedAction;
        AErrMsg := AInstance.ClassName + '.' + APropName + ' is write-only';
        exit;
      end;
    { Compute the kind tag (parallel to ListReadableProperties' switch so the AI sees the same vocabulary in availableProperties[].kind and in the successful read's 'kind' field). }
    case Prop.PropertyType.TypeKind of
      tkString, tkLString, tkWString, tkUString: AKind := 'string';
      tkInteger:
        if Prop.PropertyType.Handle = TypeInfo(TAlphaColor)
        then AKind := 'alphacolor'
        else
          if Prop.PropertyType.Handle = TypeInfo(TColor)
          then AKind := 'color'
          else AKind := 'integer';
      tkInt64:                                    AKind := 'int64';
      tkEnumeration:
        { Same bool-family rule as ListReadableProperties above — the two must agree, or the AI sees 'boolean' in availableProperties and 'enum' on the read. }
        if (Prop.PropertyType.Handle = TypeInfo(Boolean)) or IsBoolFamilyType(Prop.PropertyType.Handle)
        then AKind := 'boolean'
        else AKind := 'enum';
      tkSet:                                      AKind := 'set';
      tkFloat:                                    AKind := 'float';
      tkClass:
      begin
        AErrCode := ErrUnsupportedAction;
        AErrMsg := AInstance.ClassName + '.' + APropName + ' is a class-typed property — use dotted propName (e.g. "' + APropName + '.Inner") to read a leaf';
        exit;
      end;
      tkMethod:
      begin
        { An event: the value names the handler routine, AUnit its unit. }
        AKind := 'event';
        try
          EventValue := Prop.GetValue(AInstance);
        except
          on E: Exception do
            begin
              AErrCode := ErrUnsupportedAction;
              AErrMsg := AInstance.ClassName + '.' + APropName + ' getter raised ' + E.ClassName;
              BridgeLogWarn('bridge', 'TryReadGenericProperty: ' + AErrMsg);
              exit;
            end;
        end;
        if not TryDescribeEventValue(EventValue, AValue, AUnit) then
          begin
            AErrCode := ErrUnsupportedAction;
            AErrMsg := AInstance.ClassName + '.' + APropName + ' returned no method pointer';
            exit;
          end;
        exit(TRUE);
      end;
    else
      AErrCode := ErrUnsupportedAction;
      AErrMsg := AInstance.ClassName + '.' + APropName + ' has unsupported type kind';
      exit;
    end;
    if not TryReadPropertyAsString(AInstance, Prop, AValue) then
      begin
        AErrCode := ErrUnsupportedAction;
        AErrMsg := AInstance.ClassName + '.' + APropName + ' getter raised or returned no value';
        exit;
      end;
    Result := TRUE;
  finally
    Ctx.Free;
  end;
end;


function HandleReadProperty(const AReq: TBridgeRequest): TBridgeResponse;
var
  HasIndex: Boolean;
  Index: Integer;
  PathVal, NameVal: TJSONValue;
  Path, PropName: String;
  Comp: TComponent;
  ErrCode: Integer;
  ErrMsg, Value, Kind, HandlerUnit: String;
  Wrap: TJSONObject;
  FailedInstance: TObject;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'HandleReadProperty must run on the main thread');
  Result := Default(TBridgeResponse);
  Result.Id := AReq.Id;

  if AReq.Args = NIL then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'read_property requires args.path and args.propName';
      exit;
    end;
  PathVal := AReq.Args.GetValue('path');
  NameVal := AReq.Args.GetValue('propName');
  if not (PathVal is TJSONString) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'read_property requires args.path (string)';
      exit;
    end;
  if not (NameVal is TJSONString) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'read_property requires args.propName (string)';
      exit;
    end;
  if not TryParseItemIndexArg(AReq.Args, 'read_property', HasIndex, Index, ErrMsg) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := ErrMsg;
      exit;
    end;
  Path := TJSONString(PathVal).Value;
  PropName := TJSONString(NameVal).Value;

  Comp := ResolvePathOrFail(Path, Result);
  if Comp = NIL then exit;
  { No Enabled check — reading a disabled control is exactly the scenario a debug-channel user needs (e.g. "why is btnSave disabled? what's its Tag?"). }
  if HasIndex then
    begin
      ReadCheckListItem(Comp, Path, PropName, Index, Result);
      exit;
    end;

  if not TryReadGenericProperty(Comp, PropName, Value, Kind, HandlerUnit, ErrCode, ErrMsg, FailedInstance) then
    begin
      Result.Ok := FALSE;
      Result.ErrorCode := ErrCode;
      Result.ErrorMessage := ErrMsg;
      if ErrCode = ErrRttiPropertyMissing then
        begin
          Result.ErrorData := TJSONObject.Create;
          if FailedInstance = NIL
          then FailedInstance := Comp;
          try
            Result.ErrorData.AddPair('availableProperties', ListReadableProperties(FailedInstance));
          except
            FreeAndNil(Result.ErrorData);   // same OOM-class guard as HandleSetProperty
            raise;
          end;
        end;
      exit;
    end;

  Wrap := TJSONObject.Create;
  Wrap.AddPair('path', Path);
  Wrap.AddPair('propName', PropName);
  Wrap.AddPair('value', Value);
  Wrap.AddPair('kind', Kind);
  if HandlerUnit <> ''
  then Wrap.AddPair('unit', HandlerUnit);   // events only: the unit of the handler's class
  Result.Ok := TRUE;
  Result.ResultJson := Wrap;
end;


{ Build the exclude list for native-dialog enumeration: every VCL form window plus the hidden Application window.
  These are OUR windows — never OS dialogs — so excluding them keeps the enumeration to genuine native dialogs.
  HandleAllocated guards against forcing a handle on a form that isn't realized (an unrealized form is off-screen anyway). }
function BuildVclDialogExclude: TArray<NativeUInt>;
var
  i, n: Integer;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'BuildVclDialogExclude: VCL touched off the main thread');
  SetLength(Result, Screen.FormCount + 1);
  n := 0;
  for i := 0 to Screen.FormCount - 1 do
    if Screen.Forms[i].HandleAllocated then
      begin
        Result[n] := NativeUInt(Screen.Forms[i].Handle);
        Inc(n);
      end;
  Result[n] := NativeUInt(Application.Handle);
  Inc(n);
  SetLength(Result, n);
end;


{ dismiss_dialog — reach native Win32 dialogs (MessageBox / Task Dialog / common dialogs) that the component-tree tools cannot see.
  With no 'button' arg it just lists the dialogs currently up (discovery); with 'button' it dispatches that button to dismiss one. }
function HandleDismissDialog(const AReq: TBridgeRequest): TBridgeResponse;
var
  ButtonVal, HwndVal, FileNameVal: TJSONValue;
  Selector, FileName: String;
  HasButton: Boolean;
  TargetDlg: NativeUInt;
  Exclude: TArray<NativeUInt>;
  Wrap: TJSONObject;
  HwndInt: Int64;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'HandleDismissDialog must run on the main thread');
  Result := Default(TBridgeResponse);
  Result.Id := AReq.Id;

  Selector := '';
  FileName := '';
  HasButton := FALSE;
  TargetDlg := 0;
  if AReq.Args <> NIL then
    begin
      ButtonVal := AReq.Args.GetValue('button');
      if ButtonVal is TJSONString then
        begin
          Selector := TJSONString(ButtonVal).Value;
          HasButton := Trim(Selector) <> '';
        end;
      FileNameVal := AReq.Args.GetValue('fileName');
      if FileNameVal <> NIL then
        begin
          { A wrong type is refused, never ignored: an ignored name would let the button be clicked with whatever the box holds. }
          if not (FileNameVal is TJSONString) then
            begin
              Result.Ok := FALSE; Result.ErrorCode := ErrInvalidRequest;
              Result.ErrorMessage := 'dismiss_dialog args.fileName must be a string';
              exit;
            end;
          FileName := TJSONString(FileNameVal).Value;
        end;
      HwndVal := AReq.Args.GetValue('hwnd');
      if HwndVal <> NIL then
        begin
          { Reject a present-but-malformed hwnd (fractional / out-of-range / non-number) with ErrInvalidRequest rather than silently falling back to the topmost dialog — a typo'd handle must not dismiss an unintended dialog, and AsInt64 would otherwise raise here. }
          if not TryJsonInt64(HwndVal, HwndInt) then
            begin
              Result.Ok := FALSE; Result.ErrorCode := ErrInvalidRequest;
              Result.ErrorMessage := 'dismiss_dialog args.hwnd must be an integer window handle';
              exit;
            end;
          TargetDlg := NativeUInt(HwndInt);
        end;
    end;

  if not HasButton
  then Selector := '';
  Exclude := BuildVclDialogExclude;
  Wrap := TJSONObject.Create;
  try
    Wrap.AddPair('dialogs', EnumerateNativeDialogs(Exclude));   // pre-click snapshot
    Wrap.AddPair('supported', TJSONBool.Create(NativeDialogsSupported));
    Wrap.AddPair('platform', 'windows');
    AddDismissDialogFields(Wrap, Exclude, TargetDlg, Selector, FileName);
    Result.Ok := TRUE;
    Result.ResultJson := Wrap;
    Wrap := NIL;   // ownership moved to Result
  finally
    if Wrap <> NIL
    then FreeAndNil(Wrap);
  end;
end;


{ set_keep_awake — VCL/Windows target: always a no-op.
  The screen-off app freeze that motivates keep-awake is Android power management; a Windows app is never frozen by the OS while an automation client drives it.
  Accepted (not 'unknown cmd') so the shared MCP tool behaves uniformly across VCL and FMX targets. }
function HandleSetKeepAwake(const AReq: TBridgeRequest): TBridgeResponse;
var
  EnabledVal: TJSONValue;
  Enable: Boolean;
  Wrap: TJSONObject;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'HandleSetKeepAwake must run on the main thread');
  Result := Default(TBridgeResponse);
  Result.Id := AReq.Id;
  if AReq.Args = NIL then
    begin
      Result.Ok := FALSE; Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'set_keep_awake requires args.enabled';
      exit;
    end;
  EnabledVal := AReq.Args.GetValue('enabled');
  if not (EnabledVal is TJSONBool) then
    begin
      Result.Ok := FALSE; Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'set_keep_awake requires args.enabled (boolean)';
      exit;
    end;
  Enable := TJSONBool(EnabledVal).AsBoolean;
  Wrap := TJSONObject.Create;
  Wrap.AddPair('enabled', TJSONBool.Create(Enable));
  Wrap.AddPair('platform', 'windows');
  Wrap.AddPair('applied', TJSONBool.Create(FALSE));
  Result.Ok := TRUE;
  Result.ResultJson := Wrap;
end;


{ send_keys ----------------------------------------------------------------------------------------------- }

type
  { One chord of args.keys: optional modifiers and one key. }
  TKeyChord = record
    Key  : Word;
    Ctrl : Boolean;
    Shift: Boolean;
    Alt  : Boolean;
  end;


{ Parses args.keys (key names: KeyNameToVk in Autopilot.Bridge.Core): chords separated by spaces, a chord = optional modifiers (Ctrl, Shift, Alt) joined by '+', then one key name.
  Parses everything before anything is sent: on the first bad token returns FALSE and AError names it. }
function ParseKeyChords(const AKeys: String; OUT AChords: TArray<TKeyChord>; OUT AError: String): Boolean;
var
  Tokens, Parts: TArray<String>;
  Token, Part: String;
  Chord: TKeyChord;
  i, Count: Integer;

  function SplitOn(const S: String; ASep: Char; AKeepEmpty: Boolean): TArray<String>;
  var
    Start, k: Integer;
  begin
    Result := NIL;
    Start := 1;
    for k := 1 to Length(S) + 1 do
      if (k > Length(S)) or (S[k] = ASep) then
        begin
          if AKeepEmpty or (k > Start) then
            begin
              SetLength(Result, Length(Result) + 1);
              Result[High(Result)] := Copy(S, Start, k - Start);
            end;
          Start := k + 1;
        end;
  end;

begin
  AChords := NIL;
  AError := '';
  Tokens := SplitOn(AKeys, ' ', FALSE);
  Count := 0;
  SetLength(AChords, Length(Tokens));
  for Token in Tokens do
    begin
      Chord := Default(TKeyChord);
      Parts := SplitOn(Token, '+', TRUE);
      for i := 0 to High(Parts) - 1 do
        begin
          Part := UpperCase(Parts[i]);
          if Part = 'CTRL'
          then Chord.Ctrl := TRUE
          else
            if Part = 'SHIFT'
            then Chord.Shift := TRUE
            else
              if Part = 'ALT'
              then Chord.Alt := TRUE
              else
                begin
                  AError := 'unknown modifier "' + Parts[i] + '" in "' + Token + '" (use Ctrl, Shift, Alt)';
                  exit(FALSE);
                end;
        end;
      Chord.Key := KeyNameToVk(Parts[High(Parts)]);
      if Chord.Key = 0 then
        begin
          AError := 'unknown key name "' + Parts[High(Parts)] + '" in "' + Token + '"';
          exit(FALSE);
        end;
      AChords[Count] := Chord;
      Inc(Count);
    end;
  Result := TRUE;
end;


{ Keys sent inside the app, never through global input (SendInput, keybd_event): the messages go straight to the target window, the way TApplication.ProcessMessage hands a key from the queue to it:
    1. CN_KEYDOWN / CN_SYSKEYDOWN first (TApplication.IsKeyMsg in Vcl.Forms.pas sends CN_BASE + Msg).
       TWinControl.CNKeyDown (Vcl.Controls.pas) runs IsMenuKey (the form's IsShortCut: action and menu ShortCuts, KeyPreview of OnShortCut) and CM_DIALOGKEY (TCustomButton.CMDialogKey: the Default button on Enter, the Cancel button on Escape).
    2. If it was not taken: WM_KEYDOWN (TWinControl.WMKeyDown -> DoKeyDown: KeyPreview, then OnKeyDown), then TranslateMessage makes the WM_CHAR from the keyboard state; it goes through CN_CHAR, then WM_CHAR (DoKeyPress: OnKeyPress; the edit control inserts the character).
    3. CN_KEYUP, then WM_KEYUP (OnKeyUp).
  The modifiers are pressed only in this thread's keyboard state (SetKeyboardState), so GetKeyState - which KeyDataToShiftState and ShortCut matching read - sees them.
  The old state is restored in a finally.
  No window is activated or raised. }
procedure DeliverPostedChars(AWnd: HWND); forward;

procedure SendChordToWindow(AWnd: HWND; const AChord: TKeyChord);
var
  Saved, State: TKeyboardState;
  Msg: TMsg;
  DownMsg, UpMsg: UINT;
  Down, Up: NativeUInt;
  UseSys: Boolean;

  procedure SetPressed(AVk: Byte; APressed: Boolean);
  begin
    if APressed
    then State[AVk] := State[AVk] or $80
    else State[AVk] := State[AVk] and $7F;
  end;

begin
  if not GetKeyboardState(Saved)
  then RaiseLastOSError;
  try
    State := Saved;
    State[VK_CAPITAL] := State[VK_CAPITAL] and $FE;   // Caps Lock off, so 'A' types 'a' like on a fresh keyboard
    SetPressed(VK_CONTROL, AChord.Ctrl);  SetPressed(VK_LCONTROL, AChord.Ctrl);  SetPressed(VK_RCONTROL, FALSE);
    SetPressed(VK_SHIFT,   AChord.Shift); SetPressed(VK_LSHIFT,   AChord.Shift); SetPressed(VK_RSHIFT,   FALSE);
    SetPressed(VK_MENU,    AChord.Alt);   SetPressed(VK_LMENU,    AChord.Alt);   SetPressed(VK_RMENU,    FALSE);
    SetPressed(Byte(AChord.Key), TRUE);
    if not SetKeyboardState(State)
    then RaiseLastOSError;

    { WM_KEYDOWN lParam: repeat count 1, scan code in bits 16..23, extended-key flag (bit 24) for the navigation keys, context code (bit 29) when Alt is down.
      Windows sends WM_SYSKEYDOWN for a key pressed with Alt and without Ctrl. }
    UseSys := AChord.Alt and not AChord.Ctrl;
    Down := 1 or (NativeUInt(MapVirtualKeyW(AChord.Key, MAPVK_VK_TO_VSC)) shl 16);
    if Byte(AChord.Key) in [VK_INSERT, VK_DELETE, VK_HOME, VK_END, VK_PRIOR, VK_NEXT, VK_UP, VK_DOWN, VK_LEFT, VK_RIGHT]
    then Down := Down or (NativeUInt(1) shl 24);
    if AChord.Alt
    then Down := Down or (NativeUInt(1) shl 29);
    Up := Down or (NativeUInt(1) shl 30) or (NativeUInt(1) shl 31);
    if UseSys
    then
      begin
        DownMsg := WM_SYSKEYDOWN;
        UpMsg   := WM_SYSKEYUP;
      end
    else
      begin
        DownMsg := WM_KEYDOWN;
        UpMsg   := WM_KEYUP;
      end;

    if SendMessageW(AWnd, CN_BASE + DownMsg, AChord.Key, LPARAM(Down)) = 0
    then
      if IsWindow(AWnd) then
        begin
          SendMessageW(AWnd, DownMsg, AChord.Key, LPARAM(Down));
          if IsWindow(AWnd) then
            begin
              Msg := Default(TMsg);
              Msg.hwnd    := AWnd;
              Msg.message := DownMsg;
              Msg.wParam  := AChord.Key;
              Msg.lParam  := LPARAM(Down);
              TranslateMessage(Msg);
              DeliverPostedChars(AWnd);
            end;
        end;

    SetPressed(Byte(AChord.Key), FALSE);
    if not SetKeyboardState(State)
    then RaiseLastOSError;
    if IsWindow(AWnd)
    then
      if SendMessageW(AWnd, CN_BASE + UpMsg, AChord.Key, LPARAM(Up)) = 0
      then
        if IsWindow(AWnd)
        then SendMessageW(AWnd, UpMsg, AChord.Key, LPARAM(Up));
  finally
    SetKeyboardState(Saved);
  end;
end;


{ Delivers the character messages waiting in this thread's queue for AWnd or for one of its child windows, each to the window it was posted to, the way TApplication.ProcessMessage would: first CN_BASE + message to the nearest VCL control (TApplication.IsKeyMsg, Vcl.Forms.pas), then, if that control did not take it, the message itself.
  PeekMessage with a window handle also returns the messages of that window's children ("or any of its children as specified by the IsChild function", https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-peekmessagew).
  So a message must go to CharMsg.hwnd, never to AWnd: an editing TStringGrid posts each typed character to its in-place editor (TCustomGrid.ShowEditorChar, Vcl.Grids.pas); sent back to the grid, the character was posted again, and the main thread looped for ever.
  MaxChars ends the loop when a handler posts a new character for each one it gets. }
procedure DeliverPostedChars(AWnd: HWND);
const
  MaxChars = 1000;
var
  CharMsg: TMsg;
  KeyWnd: HWND;
  Count: Integer;

  function takeNext: Boolean;
  begin
    Result := PeekMessageW(CharMsg, AWnd, WM_CHAR, WM_DEADCHAR, PM_REMOVE)
           or PeekMessageW(CharMsg, AWnd, WM_SYSCHAR, WM_SYSDEADCHAR, PM_REMOVE);
  end;

begin
  Count := 0;
  while (Count < MaxChars) and IsWindow(AWnd) and takeNext do
    begin
      Inc(Count);
      if not IsWindow(CharMsg.hwnd) then Continue;
      KeyWnd := CharMsg.hwnd;
      while (KeyWnd <> 0) and not IsVCLControl(KeyWnd) do
        KeyWnd := GetParent(KeyWnd);
      if KeyWnd = 0
      then KeyWnd := CharMsg.hwnd;
      if SendMessageW(KeyWnd, CN_BASE + CharMsg.message, CharMsg.wParam, CharMsg.lParam) = 0
      then
        if IsWindow(CharMsg.hwnd)
        then SendMessageW(CharMsg.hwnd, CharMsg.message, CharMsg.wParam, CharMsg.lParam);
    end;
  if Count >= MaxChars
  then BridgeLogWarn('bridge', 'send_keys: stopped after ' + IntToStr(MaxChars) + ' character messages: a handler posts a new character for each one it gets');
end;


{ Types one UTF-16 character. A character the keyboard layout reaches with no modifier or with Shift is sent as that key press (VkKeyScanW), so OnKeyDown/OnKeyUp fire as for real typing; any other character (AltGr, other scripts) goes as a bare WM_CHAR. }
procedure TypeCharToWindow(AWnd: HWND; ACh: Char);
var
  Scan: SHORT;
  Chord: TKeyChord;
begin
  Scan := VkKeyScanW(ACh);
  if (Scan <> -1) and ((Hi(Word(Scan)) and not 1) = 0) and (Lo(Word(Scan)) <> 0)
  then
    begin
      Chord := Default(TKeyChord);
      Chord.Key   := Lo(Word(Scan));
      Chord.Shift := (Hi(Word(Scan)) and 1) <> 0;
      SendChordToWindow(AWnd, Chord);
    end
  else
    begin
      if SendMessageW(AWnd, CN_CHAR, Ord(ACh), 1) = 0
      then
        if IsWindow(AWnd)
        then SendMessageW(AWnd, WM_CHAR, Ord(ACh), 1);
      if IsWindow(AWnd)
      then DeliverPostedChars(AWnd);   // the character the control posted on (a grid to its in-place editor) arrives now, before the next key
    end;
end;


function HandleSendKeys(const AReq: TBridgeRequest): TBridgeResponse;
var
  PathVal, KeysVal, TextVal: TJSONValue;
  Path, Keys, Text, ParseError, TargetPath: String;
  Chords: TArray<TKeyChord>;
  Comp: TComponent;
  Ctrl: TWinControl;
  Form: TCustomForm;
  Enabled: Boolean;
  Wnd: HWND;
  i, Sent: Integer;
  Wrap: TJSONObject;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'HandleSendKeys must run on the main thread');
  Result := Default(TBridgeResponse);
  Result.Id := AReq.Id;
  Result.Ok := FALSE;
  Result.ErrorCode := ErrInvalidRequest;

  Path := '';
  Keys := '';
  Text := '';
  if AReq.Args <> NIL then
    begin
      PathVal := AReq.Args.GetValue('path');
      KeysVal := AReq.Args.GetValue('keys');
      TextVal := AReq.Args.GetValue('text');
      if ((PathVal <> NIL) and not (PathVal is TJSONString)) or ((KeysVal <> NIL) and not (KeysVal is TJSONString)) or ((TextVal <> NIL) and not (TextVal is TJSONString)) then
        begin
          Result.ErrorMessage := 'send_keys args.path, args.keys and args.text must be strings';
          exit;
        end;
      if PathVal <> NIL
      then Path := TJSONString(PathVal).Value;
      if KeysVal <> NIL
      then Keys := TJSONString(KeysVal).Value;
      if TextVal <> NIL
      then Text := TJSONString(TextVal).Value;
    end;
  if (Trim(Keys) = '') and (Text = '') then
    begin
      Result.ErrorMessage := 'send_keys requires args.keys or args.text';
      exit;
    end;
  if not ParseKeyChords(Keys, Chords, ParseError) then
    begin
      Result.ErrorMessage := 'send_keys: ' + ParseError;
      exit;
    end;

  { # Target }
  if Path <> ''
  then
    begin
      Comp := ResolvePathOrFail(Path, Result);
      if Comp = NIL then exit;
      if TryGetEnabled(Comp, Enabled) and not Enabled then
        begin
          Result.ErrorCode := ErrControlDisabled;
          Result.ErrorMessage := Comp.Name + ' is disabled';
          exit;
        end;
      if not (Comp is TWinControl) then
        begin
          Result.ErrorCode := ErrUnsupportedAction;
          Result.ErrorMessage := Comp.ClassName + ' cannot take the keyboard focus (not a windowed control)';
          exit;
        end;
      Ctrl := TWinControl(Comp);
      { Focus inside the app only: TCustomForm.SetActiveControl calls SetFocus only when the form is the active one (Vcl.Forms.pas), so it never activates a window or takes the focus from another application. }
      Form := GetParentForm(Ctrl);
      if (Form <> NIL) and (Form <> Ctrl) and Ctrl.CanFocus then
        begin
          if Form.ActiveControl <> Ctrl
          then Form.ActiveControl := Ctrl;
          { An inactive form gets no WM_SETFOCUS, so TCustomForm.SetFocusedControl never sends CM_FOCUSCHANGED and a button that had the focus earlier keeps acting as the default (TCustomButton.CMFocusChanged): Enter would click it.
            Send the notification SetFocusedControl would send. }
          if not Form.Active
          then Form.Perform(CM_FOCUSCHANGED, 0, LPARAM(Ctrl));
        end;
    end
  else
    begin
      Form := Screen.ActiveForm;
      if Form = NIL
      then Form := Application.MainForm;
      if Form = NIL then
        begin
          Result.ErrorCode := ErrNotFound;
          Result.ErrorMessage := 'send_keys: no path given and the app has no active form';
          exit;
        end;
      Ctrl := Form.ActiveControl;
      if Ctrl = NIL
      then Ctrl := Form
      else
        if not Form.Active
        then Form.Perform(CM_FOCUSCHANGED, 0, LPARAM(Ctrl));   // see the path branch above
    end;

  TargetPath := ReferenceFor(Ctrl);
  Wnd := Ctrl.Handle;

  { # Send: text first, then the chords. A handler may free the control (Escape closing its form): IsWindow stops the rest. }
  Sent := 0;
  for i := 1 to Length(Text) do
    begin
      if not IsWindow(Wnd) then Break;
      TypeCharToWindow(Wnd, Text[i]);
      Inc(Sent);
    end;
  for i := 0 to High(Chords) do
    begin
      if not IsWindow(Wnd) then Break;
      SendChordToWindow(Wnd, Chords[i]);
      Inc(Sent);
    end;

  Wrap := TJSONObject.Create;
  Wrap.AddPair('keysSent', TJSONNumber.Create(Sent));
  Wrap.AddPair('target', TargetPath);
  Wrap.AddPair('via', 'keymessages');
  Result.ErrorCode := 0;
  Result.Ok := TRUE;
  Result.ResultJson := Wrap;
end;


{ layout_check -------------------------------------------------------------------------------------------
  Shows on a 96 PPI screen what a form looks like at 150 % and 200 % Windows scale.
  The form is scaled with TCustomForm.ScaleForPPI, the routine VCL itself calls when a form moves to a monitor with another scale (WMDpiChanged, Vcl.Forms.pas). }

const
  LayoutTolerance  = 2;     // Pixels. A scale round trip (96 -> 144 -> 96) moves controls by about 2 px
  LayoutMinPPI     = 48;
  LayoutMaxPPI     = 480;
  LayoutMaxListed  = 200;   // Fault entries in one answer; more sets truncated:true

type
  TCustomLabelAccess = class(TCustomLabel);   // breaks protected scope for AutoSize and WordWrap

  { One layout fault. Kind + Control is the key that compares the faults of two scales. }
  TLayoutFault = record
    Kind        : String;    // OUTSIDE, OVERLAP, TEXT_WIDE, TEXT_TALL
    Control     : String;
    Detail      : String;
    NotVisible  : Boolean;   // the control itself has Visible = False
    HiddenParent: Boolean;   // a parent below the form is hidden: listed, not counted
  end;
  TLayoutFaults = TArray<TLayoutFault>;


{ Scales a form to APPI and keeps its current client size (scaled), not its DFM size.
  A Width or Height set at run time puts sfWidth/sfHeight into ScalingFlags; ScaleForPPI then scales the DFM size instead (TCustomForm.ScaleForPPIRect, Vcl.Forms.pas),
  so the flags are removed first, and the client size is set afterwards.
  Same PPI: ScaleForPPIRect would reset the client size to the DFM size, so nothing is done.
  Returns FALSE when VCL did not scale the form: Scaled = False, or a parented form with no handle (TCustomForm.ScaleForPPI, Vcl.Forms.pas). }
function ScaleFormKeepSize(AForm: TCustomForm; APPI: Integer): Boolean;
var
  OldPPI, OldClientW, OldClientH: Integer;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'ScaleFormKeepSize: VCL touched off the main thread');
  OldPPI := AForm.PixelsPerInch;
  if APPI = OldPPI then EXIT(TRUE);

  OldClientW := AForm.ClientWidth;
  OldClientH := AForm.ClientHeight;
  TControlAccess(AForm).ScalingFlags := TControlAccess(AForm).ScalingFlags - [sfWidth, sfHeight];
  AForm.ScaleForPPI(APPI);
  if AForm.PixelsPerInch <> APPI then EXIT(FALSE);
  AForm.ClientWidth  := MulDiv(OldClientW, APPI, OldPPI);
  AForm.ClientHeight := MulDiv(OldClientH, APPI, OldPPI);
  Result := TRUE;
end;


{ The control's place in the visual tree: Form.Panel1.Button1.
  An unnamed control gets <Class#N>, N = its index among the siblings of the same class (from 1), so two unnamed labels of one panel get two keys.
  ScaleForPPI never reorders Controls[], so the same control gets the same name at every scale. }
function LayoutName(ACtrl: TControl): String;
var
  i, N: Integer;
  Parent: TWinControl;
begin
  if ACtrl.Name <> ''
  then Result := ACtrl.Name
  else
    begin
      N := 0;
      Parent := ACtrl.Parent;
      if Parent <> NIL then
        for i := 0 to Parent.ControlCount - 1 do
          begin
            if Parent.Controls[i].ClassType = ACtrl.ClassType then Inc(N);
            if Parent.Controls[i] = ACtrl then Break;
          end;
      Result := '<' + ACtrl.ClassName + '#' + IntToStr(N) + '>';
    end;
  if ACtrl.Parent <> NIL
  then Result := LayoutName(ACtrl.Parent) + '.' + Result;
end;


{ TRUE when a parent of ACtrl below its form has Visible = False, so ACtrl does not show even with its own Visible = TRUE.
  A tab sheet counts as hidden only when its tab is hidden: the page control hides every sheet but the active one (TPageControl.ChangeActivePage, Vcl.ComCtrls.pas). }
function LayoutHiddenParent(ACtrl: TControl): Boolean;
var
  P: TWinControl;
begin
  P := ACtrl.Parent;
  while (P <> NIL) and not (P is TCustomForm) do
    begin
      if P is TTabSheet then
        begin
          if not TTabSheet(P).TabVisible then EXIT(TRUE);
        end
      else
        if not P.Visible then EXIT(TRUE);
      P := P.Parent;
    end;
  Result := FALSE;
end;


{ Every window of the form gets its handle, so TWinControl.AlignControl (it exits without a handle) arranges the aligned controls.
  A control with Visible = False gets a window without WS_VISIBLE: nothing comes on screen. }
procedure LayoutHandles(ACtrl: TWinControl);
var
  i: Integer;
begin
  ACtrl.HandleNeeded;
  for i := 0 to ACtrl.ControlCount - 1 do
    if ACtrl.Controls[i] is TWinControl
    then LayoutHandles(TWinControl(ACtrl.Controls[i]));
end;


procedure LayoutRealign(ACtrl: TWinControl);
var
  i: Integer;
begin
  ACtrl.Realign;
  for i := 0 to ACtrl.ControlCount - 1 do
    if ACtrl.Controls[i] is TWinControl
    then LayoutRealign(TWinControl(ACtrl.Controls[i]));
end;


{ Width and height of the control's caption in its own font, in pixels. AMaxWidth > 0 wraps the text at that width. }
function LayoutTextSize(ACtrl: TControl; AMaxWidth: Integer): TSize;
var
  DC: HDC;
  OldFont: HGDIOBJ;
  R: TRect;
  Text: String;
begin
  Text := StripHotkey(TControlAccess(ACtrl).Caption);
  Result.cx := 0;
  Result.cy := 0;
  DC := GetDC(0);
  try
    OldFont := SelectObject(DC, TControlAccess(ACtrl).Font.Handle);
    try
      if AMaxWidth > 0 then
        begin
          R := Rect(0, 0, AMaxWidth, 0);
          DrawText(DC, PChar(Text), Length(Text), R, DT_CALCRECT or DT_WORDBREAK or DT_NOPREFIX);
          Result.cx := R.Width;
          Result.cy := R.Height;
        end
      else
        GetTextExtentPoint32(DC, PChar(Text), Length(Text), Result);
    finally
      SelectObject(DC, OldFont);
    end;
  finally
    ReleaseDC(0, DC);
  end;
end;


procedure AddLayoutFault(var AFaults: TLayoutFaults; const AKind, AControl, ADetail: String; ANotVisible, AHiddenParent: Boolean);
var
  F: TLayoutFault;
begin
  F.Kind         := AKind;
  F.Control      := AControl;
  F.Detail       := ADetail;
  F.NotVisible   := ANotVisible;
  F.HiddenParent := AHiddenParent;
  AFaults := AFaults + [F];
end;


{ Collects the faults of ACtrl and of all its children: a control outside its parent's client area, two visible siblings that overlap, a caption larger than its control. }
procedure CollectLayoutFaults(ACtrl: TControl; APPI: Integer; var AFaults: TLayoutFaults);
var
  R, Overlap: TRect;
  Excess, Need, i, j: Integer;
  Size: TSize;
  NotVisible, HiddenParent: Boolean;
  Parent: TWinControl;
  A, B: TControl;
  NameA, NameB, Tmp: String;
begin
  NotVisible   := not ACtrl.Visible;
  HiddenParent := LayoutHiddenParent(ACtrl);

  { # Leaves the client area of its parent }
  if (ACtrl.Parent <> NIL) and not (ACtrl.Parent is TScrollBox) then
    begin
      R := ACtrl.BoundsRect;
      Excess := R.Right - ACtrl.Parent.ClientWidth;
      if R.Bottom - ACtrl.Parent.ClientHeight > Excess then Excess := R.Bottom - ACtrl.Parent.ClientHeight;
      if -R.Left > Excess then Excess := -R.Left;
      if -R.Top  > Excess then Excess := -R.Top;
      if Excess > LayoutTolerance
      then AddLayoutFault(AFaults, 'OUTSIDE', LayoutName(ACtrl),
             IntToStr(Excess) + ' px outside its parent: bounds ' + IntToStr(R.Left) + ',' + IntToStr(R.Top) + ',' + IntToStr(R.Right) + ',' + IntToStr(R.Bottom) +
             ', parent client ' + IntToStr(ACtrl.Parent.ClientWidth) + ' x ' + IntToStr(ACtrl.Parent.ClientHeight), NotVisible, HiddenParent);
    end;

  { # Caption larger than the control }
  if (ACtrl is TCustomLabel) and not TCustomLabelAccess(ACtrl).AutoSize then
    begin
      if TCustomLabelAccess(ACtrl).WordWrap then
        begin
          Size := LayoutTextSize(ACtrl, ACtrl.Width);
          if Size.cy > ACtrl.Height + LayoutTolerance
          then AddLayoutFault(AFaults, 'TEXT_TALL', LayoutName(ACtrl), 'text needs ' + IntToStr(Size.cy) + ' px height, label has ' + IntToStr(ACtrl.Height), NotVisible, HiddenParent);
        end
      else
        begin
          Size := LayoutTextSize(ACtrl, 0);
          if Size.cx > ACtrl.Width + LayoutTolerance
          then AddLayoutFault(AFaults, 'TEXT_WIDE', LayoutName(ACtrl), 'text needs ' + IntToStr(Size.cx) + ' px, label has ' + IntToStr(ACtrl.Width), NotVisible, HiddenParent);
        end;
    end
  else
    if (ACtrl is TCustomCheckBox) or (ACtrl is TRadioButton) or (ACtrl is TButton) then
      begin
        Size := LayoutTextSize(ACtrl, 0);
        if ACtrl is TButton
        then Need := Size.cx + MulDiv(8, APPI, 96)     // the text margins of a push button
        else Need := Size.cx + MulDiv(17, APPI, 96);   // the 13 px box (at 96 PPI) and the gap before the text
        if Need > ACtrl.Width + LayoutTolerance
        then AddLayoutFault(AFaults, 'TEXT_WIDE', LayoutName(ACtrl), 'text and box need ' + IntToStr(Need) + ' px, control has ' + IntToStr(ACtrl.Width), NotVisible, HiddenParent);
      end;

  if not (ACtrl is TWinControl) then EXIT;

  { # Two visible children of this control that overlap }
  Parent := TWinControl(ACtrl);
  for i := 0 to Parent.ControlCount - 1 do
    for j := i + 1 to Parent.ControlCount - 1 do
      begin
        A := Parent.Controls[i];
        B := Parent.Controls[j];
        if not A.Visible or not B.Visible then Continue;
        if (A is TTabSheet) and (B is TTabSheet) then Continue;
        if IntersectRect(Overlap, A.BoundsRect, B.BoundsRect) and (Overlap.Width > LayoutTolerance) and (Overlap.Height > LayoutTolerance) then
          begin
            NameA := LayoutName(A);
            NameB := LayoutName(B);
            if CompareText(NameA, NameB) > 0 then
              begin
                Tmp := NameA;
                NameA := NameB;
                NameB := Tmp;
              end;
            AddLayoutFault(AFaults, 'OVERLAP', NameA + ' + ' + NameB, IntToStr(Overlap.Width) + ' x ' + IntToStr(Overlap.Height) + ' px', FALSE, LayoutHiddenParent(A));
          end;
      end;

  for i := 0 to Parent.ControlCount - 1 do
    CollectLayoutFaults(Parent.Controls[i], APPI, AFaults);
end;


function LayoutFaultKey(const AFault: TLayoutFault): String;
begin
  Result := AFault.Kind + #9 + AFault.Control;
end;


function LayoutFaultJson(const AFault: TLayoutFault; APPI: Integer): TJSONObject;
begin
  Result := TJSONObject.Create;
  if APPI > 0
  then Result.AddPair('ppi', TJSONNumber.Create(APPI));
  Result.AddPair('kind', AFault.Kind);
  Result.AddPair('control', AFault.Control);
  Result.AddPair('detail', AFault.Detail);
  if AFault.NotVisible
  then Result.AddPair('visible', TJSONBool.Create(FALSE));
  if AFault.HiddenParent
  then Result.AddPair('hiddenParent', TJSONBool.Create(TRUE));
end;


{ The body of CheckFormLayout: fills ANode, the form's node. }
procedure CheckFormLayoutInto(AForm: TCustomForm; ANode: TJSONObject; var AListed: Integer; var ATruncated: Boolean; OUT AError: String);
const
  CheckPPIs: array[0..1] of Integer = (144, 192);
var
  Width96, Height96, PPI, WantW, WantH, i, NewCount, HiddenCount: Integer;
  Base: TStringList;
  Faults: TLayoutFaults;
  OldArr, NewArr, Notes: TJSONArray;
begin
  AError := '';
  ANode.AddPair('form', AForm.Name);
  if AForm.PixelsPerInch <> 96 then
    begin
      AError := 'form ' + AForm.Name + ' is at ' + IntToStr(AForm.PixelsPerInch) + ' PPI; the check starts from 96. Call layout_check with ppi 96 first, or check it on a 96 PPI monitor';
      EXIT;
    end;

  NewCount := 0;
  HiddenCount := 0;
  Base := TStringList.Create;
  try
    Base.Sorted := TRUE;
    Base.Duplicates := dupIgnore;
    LayoutHandles(AForm);
    Width96  := AForm.ClientWidth;    // client size: Windows draws the frame at the screen's PPI, so the frame does not grow with ScaleForPPI
    Height96 := AForm.ClientHeight;
    ANode.AddPair('class', AForm.ClassName);
    ANode.AddPair('visible', TJSONBool.Create(AForm.Visible));
    ANode.AddPair('clientWidth', TJSONNumber.Create(Width96));
    ANode.AddPair('clientHeight', TJSONNumber.Create(Height96));

    { # Faults at 96 PPI: the base }
    LayoutRealign(AForm);
    Faults := NIL;
    CollectLayoutFaults(AForm, 96, Faults);
    OldArr := TJSONArray.Create;
    ANode.AddPair('old', OldArr);
    for i := 0 to High(Faults) do
      begin
        Base.Add(LayoutFaultKey(Faults[i]));
        if AListed < LayoutMaxListed then
          begin
            OldArr.AddElement(LayoutFaultJson(Faults[i], 0));
            Inc(AListed);
          end
        else ATruncated := TRUE;
      end;
    ANode.AddPair('oldFaults', TJSONNumber.Create(Base.Count));

    { # Faults at 144 and 192 PPI that 96 does not have }
    NewArr := TJSONArray.Create;
    Notes  := TJSONArray.Create;
    ANode.AddPair('faults', NewArr);
    ANode.AddPair('notes', Notes);
    { A minimized window gets no WM_SIZE when ScaleForPPI resizes it, so the form's OnResize code does not run (measured on the VCL demo: a fault planted in OnResize was found on the normal window, not on the minimized one). }
    if AForm.HandleAllocated and IsIconic(AForm.Handle) then
      begin
        ANode.AddPair('minimized', TJSONBool.Create(TRUE));
        Notes.Add('The form is minimized: its OnResize code does not run while it is scaled, so faults that OnResize code makes are not seen. Restore the window and check again');
      end;
    try
      for PPI in CheckPPIs do
        begin
          if not ScaleFormKeepSize(AForm, PPI) then
            begin
              AError := 'form ' + AForm.Name + ' did not scale to ' + IntToStr(PPI) + ' PPI (Scaled = False, or a parented form with no window): its layout cannot be checked this way';
              EXIT;
            end;
          LayoutRealign(AForm);

          WantW := MulDiv(Width96,  PPI, 96);
          WantH := MulDiv(Height96, PPI, 96);
          if (Abs(AForm.ClientWidth - WantW) > WantW div 50) or (Abs(AForm.ClientHeight - WantH) > WantH div 50)
          then Notes.Add('At ' + IntToStr(PPI) + ' PPI the client size is ' + IntToStr(AForm.ClientWidth) + ' x ' + IntToStr(AForm.ClientHeight) +
                         ', not the expected ' + IntToStr(WantW) + ' x ' + IntToStr(WantH) + ' (Windows limits a window to about the screen size, or Constraints): faults at this PPI may come from that limit');

          Faults := NIL;
          CollectLayoutFaults(AForm, PPI, Faults);
          for i := 0 to High(Faults) do
            if Base.IndexOf(LayoutFaultKey(Faults[i])) < 0 then
              begin
                if Faults[i].HiddenParent
                then Inc(HiddenCount)
                else Inc(NewCount);
                if AListed < LayoutMaxListed then
                  begin
                    NewArr.AddElement(LayoutFaultJson(Faults[i], PPI));
                    Inc(AListed);
                  end
                else ATruncated := TRUE;
              end;

          ScaleFormKeepSize(AForm, 96);
          AForm.ClientWidth  := Width96;   // the exact start size: Windows may have limited the scaled window to the screen size
          AForm.ClientHeight := Height96;
          LayoutRealign(AForm);
        end;
    finally
      if AForm.PixelsPerInch <> 96 then
        begin
          ScaleFormKeepSize(AForm, 96);
          AForm.ClientWidth  := Width96;
          AForm.ClientHeight := Height96;
          LayoutRealign(AForm);
        end;
    end;
    ANode.AddPair('newFaults', TJSONNumber.Create(NewCount));
    ANode.AddPair('hiddenParentFaults', TJSONNumber.Create(HiddenCount));
  finally
    FreeAndNil(Base);
  end;
end;


{ Checks one form at 96, 144 and 192 PPI, from its current client size, and puts that size back afterwards, also when a check raises.
  The faults at 96 are old (not HiDPI faults): only counted and listed in 'old'. A fault whose key is not among them is new.
  AListed counts the fault entries of the whole answer; past LayoutMaxListed the entries are dropped and ATruncated is set.
  Returns the form's node; AError <> '' when the form could not be checked (then the node holds only form and error). }
function CheckFormLayout(AForm: TCustomForm; var AListed: Integer; var ATruncated: Boolean; OUT AError: String): TJSONObject;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'CheckFormLayout: VCL touched off the main thread');
  Result := TJSONObject.Create;
  try
    CheckFormLayoutInto(AForm, Result, AListed, ATruncated, AError);
  except
    FreeAndNil(Result);
    raise;
  end;
end;


{ layout_check: args.form (required): a form name, or '*' for every form in Screen.Forms that has a name.
  Without args.ppi: checks the form(s) at 96, 144 and 192 PPI and answers the faults that the scale adds.
  With args.ppi (48..480): scales the one form to that PPI and leaves it there, so a screenshot shows it; ppi 96 scales it back. }
function HandleLayoutCheck(const AReq: TBridgeRequest): TBridgeResponse;
var
  FormVal, PPIVal: TJSONValue;
  FormName, Err: String;
  PPI64: Int64;
  Form: TCustomForm;
  Wrap, Node: TJSONObject;
  Forms: TJSONArray;
  i, Listed, TotalNew, OldPPI, OldW, OldH: Integer;
  Truncated: Boolean;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'HandleLayoutCheck must run on the main thread');
  Result := Default(TBridgeResponse);
  Result.Id := AReq.Id;
  Result.Ok := FALSE;

  FormVal := NIL;
  PPIVal  := NIL;
  if AReq.Args <> NIL then
    begin
      FormVal := AReq.Args.GetValue('form');
      PPIVal  := AReq.Args.GetValue('ppi');
    end;
  if not (FormVal is TJSONString) or (TJSONString(FormVal).Value = '') then
    begin
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'layout_check requires args.form: a form name, or * for every form';
      EXIT;
    end;
  FormName := TJSONString(FormVal).Value;

  PPI64 := 0;
  if (PPIVal <> NIL) and not (PPIVal is TJSONNull) then
    if not TryJsonInt64(PPIVal, PPI64) or (PPI64 < LayoutMinPPI) or (PPI64 > LayoutMaxPPI) then
      begin
        Result.ErrorCode := ErrInvalidRequest;
        Result.ErrorMessage := 'layout_check: args.ppi must be a whole number from ' + IntToStr(LayoutMinPPI) + ' to ' + IntToStr(LayoutMaxPPI);
        EXIT;
      end;

  if (FormName = '*') and (PPI64 <> 0) then
    begin
      Result.ErrorCode := ErrInvalidRequest;
      Result.ErrorMessage := 'layout_check: args.ppi scales one form; name the form instead of *';
      EXIT;
    end;

  Form := NIL;
  if FormName <> '*' then
    begin
      for i := 0 to Screen.FormCount - 1 do
        if SameText(Screen.Forms[i].Name, FormName) then
          begin
            Form := Screen.Forms[i];
            Break;
          end;
      if Form = NIL then
        begin
          CheckListTreeFormFilter(FormName, ScreenFormNames, Err);
          Result.ErrorCode := ErrNotFound;
          Result.ErrorMessage := StringReplace(Err, 'list_tree:', 'layout_check:', []);
          EXIT;
        end;
    end;

  { # ppi given: scale one form and leave it }
  if PPI64 <> 0 then
    begin
      OldPPI := Form.PixelsPerInch;
      OldW   := Form.Width;
      OldH   := Form.Height;
      if not ScaleFormKeepSize(Form, Integer(PPI64)) then
        begin
          Result.ErrorCode := ErrUnsupportedAction;
          Result.ErrorMessage := 'layout_check: form ' + Form.Name + ' did not scale to ' + IntToStr(PPI64) + ' PPI (Scaled = False, or a parented form with no window)';
          EXIT;
        end;
      Wrap := TJSONObject.Create;
      Wrap.AddPair('form', Form.Name);
      Wrap.AddPair('ppiBefore', TJSONNumber.Create(OldPPI));
      Wrap.AddPair('ppi', TJSONNumber.Create(Form.PixelsPerInch));
      Wrap.AddPair('widthBefore', TJSONNumber.Create(OldW));
      Wrap.AddPair('heightBefore', TJSONNumber.Create(OldH));
      Wrap.AddPair('width', TJSONNumber.Create(Form.Width));
      Wrap.AddPair('height', TJSONNumber.Create(Form.Height));
      Wrap.AddPair('visible', TJSONBool.Create(Form.Visible));
      Result.Ok := TRUE;
      Result.ResultJson := Wrap;
      EXIT;
    end;

  { # Check one form or all }
  Listed := 0;
  TotalNew := 0;
  Truncated := FALSE;
  Wrap := TJSONObject.Create;
  try
    Forms := TJSONArray.Create;
    Wrap.AddPair('forms', Forms);
    if Form <> NIL then
      begin
        Node := CheckFormLayout(Form, Listed, Truncated, Err);
        if Err <> '' then
          begin
            FreeAndNil(Node);
            Result.ErrorCode := ErrUnsupportedAction;
            Result.ErrorMessage := 'layout_check: ' + Err;
            FreeAndNil(Wrap);
            EXIT;
          end;
        Forms.AddElement(Node);
      end
    else
      for i := 0 to Screen.FormCount - 1 do
        if Screen.Forms[i].Name <> '' then
          begin
            try
              Node := CheckFormLayout(Screen.Forms[i], Listed, Truncated, Err);
              if Err <> ''
              then Node.AddPair('error', Err);
            except
              on E: Exception do
                begin
                  BridgeLogWarn('bridge', 'layout_check ' + Screen.Forms[i].Name + ' raised ' + E.ClassName + ': ' + E.Message);
                  Node := TJSONObject.Create;
                  Node.AddPair('form', Screen.Forms[i].Name);
                  Node.AddPair('error', E.ClassName + ': ' + E.Message);
                end;
            end;
            Forms.AddElement(Node);
          end;

    for i := 0 to Forms.Count - 1 do
      if TJSONObject(Forms.Items[i]).GetValue('newFaults') is TJSONNumber
      then Inc(TotalNew, TJSONNumber(TJSONObject(Forms.Items[i]).GetValue('newFaults')).AsInt);
    Wrap.AddPair('newFaults', TJSONNumber.Create(TotalNew));
    Wrap.AddPair('truncated', TJSONBool.Create(Truncated));
  except
    FreeAndNil(Wrap);
    raise;
  end;
  Result.Ok := TRUE;
  Result.ResultJson := Wrap;
end;


function Dispatch(const AReq: TBridgeRequest): TBridgeResponse;
begin
  Assert(GetCurrentThreadId = MainThreadID, 'Dispatch must run on the main thread');
  { Refuse to touch the VCL once the bridge is gone.
    A TThread.Queue entry posted with a NIL thread survives the worker's destruction — RemoveQueuedEvents(Self) in TThread.Destroy skips FThread=NIL entries (System.Classes.pas) — so a request that timed out can still fire its queued proc after StopBridge, which at app shutdown means walking Screen.Forms[] while the forms are being torn down.
    FreeAndNil clears GWorker BEFORE running the destructor, and both StopBridge and this proc run on the main thread, so the test is race-free.
    It does NOT interfere with the documented short-timeoutMs recipe (fire a click, take -32004, then dismiss_dialog): the bridge is still running there, so the queued click fires as before.
    Only StopBridge closes this door. }
  if GWorker = NIL then
    begin
      Result := Default(TBridgeResponse);
      Result.Id := AReq.Id;
      Result.Ok := FALSE;
      Result.ErrorCode := ErrInternalError;
      Result.ErrorMessage := 'bridge stopped';
      exit;
    end;
  if SameText(AReq.Cmd, 'list_tree')
  then Result := HandleListTree(AReq)
  else
    if SameText(AReq.Cmd, 'click')
    then Result := HandleClick(AReq)
    else
      if SameText(AReq.Cmd, 'get_text')
      then Result := HandleGetText(AReq)
      else
        if SameText(AReq.Cmd, 'set_text')
        then Result := HandleSetText(AReq)
        else
          if SameText(AReq.Cmd, 'set_checked')
          then Result := HandleSetChecked(AReq)
          else
            if SameText(AReq.Cmd, 'set_property')
            then Result := HandleSetProperty(AReq)
            else
              if SameText(AReq.Cmd, 'read_property')
              then Result := HandleReadProperty(AReq)
              else
                if SameText(AReq.Cmd, 'screenshot')
                then Result := HandleScreenshot(AReq)
                else
                  if SameText(AReq.Cmd, 'execute_action')
                  then Result := HandleExecuteAction(AReq)
                  else
                    if SameText(AReq.Cmd, 'set_keep_awake')
                    then Result := HandleSetKeepAwake(AReq)
                    else
                      if SameText(AReq.Cmd, 'dismiss_dialog')
                      then Result := HandleDismissDialog(AReq)
                      else
                        if SameText(AReq.Cmd, 'send_keys')
                        then Result := HandleSendKeys(AReq)
                        else
                          if SameText(AReq.Cmd, 'call_method')
                          then Result := HandleCallMethod(AReq)   // Autopilot.Bridge.Commands
                          else
                            if SameText(AReq.Cmd, 'layout_check')
                            then Result := HandleLayoutCheck(AReq)
                            else
                              begin
                                Result := Default(TBridgeResponse);
                                Result.Id := AReq.Id;
                                Result.Ok := FALSE;
                                Result.ErrorCode := ErrUnsupportedAction;
                                Result.ErrorMessage := 'unknown cmd: ' + AReq.Cmd;
                              end;
end;


procedure EnsureLock;
begin
  { Lazy lock creation — avoids using initialization (non-deterministic order).
    Race only possible during simultaneous first-time entry from multiple threads, which doesn't happen here (StartBridge is called from the main thread at startup). }
  if GLock = NIL
  then GLock := TCriticalSection.Create;
end;


procedure StartBridgeInternal(const APipeName: String);
var
  ExeName: String;
begin
  EnsureLock;
  GLock.Enter;
  try
    if GWorker <> NIL then exit;
    ExeName := ExtractFileName(ParamStr(0));
    BridgeLogInfo('bridge', 'StartBridge exe=' + ExeName + ' pipe=' + APipeName);
    BridgeLogInfo('license', LicenseHint);
    GWorker := TBridgeWorker.Create(TPipeTransport.Create(APipeName), ExeName, Dispatch);
  finally
    GLock.Leave;
  end;
end;


procedure StartBridge;
begin
  StartBridgeInternal(ComputePipeName);
end;


procedure StartBridgeOnPipe(const APipeName: String);
begin
  StartBridgeInternal(APipeName);
end;


procedure StopBridge;
begin
  if GLock = NIL then exit;   // never started
  GLock.Enter;
  try
    if GWorker = NIL then exit;
    BridgeLogInfo('bridge', 'StopBridge');
    GWorker.Terminate;
    { The worker is blocked in the transport's AcceptConnection; its destructor calls the transport's WakeAndStop to unblock it.
      Free triggers the destructor. }
    FreeAndNil(GWorker);
  finally
    GLock.Leave;
  end;
  // GLock itself is freed in the unit's finalization — keeps StopBridge cheap and race-free.
end;


function IsBridgeRunning: Boolean;
begin
  Result := GWorker <> NIL;
end;


{$ELSE}   // AUTOPILOT not defined — public surface compiles, bodies are no-ops.

procedure StartBridge;
begin
end;

procedure StartBridgeOnPipe(const APipeName: String);
begin
end;

procedure StopBridge;
begin
end;

function IsBridgeRunning: Boolean;
begin
  Result := FALSE;
end;

{$ENDIF}


{ finalization is at the bottom, never inside an IFDEF; the body is guarded instead.
  We free the lazy-created lock here so a clean test run leaks zero objects, and fall back to StopBridge if the host app forgot to call it.
  The discovery file would otherwise linger; the MCP server's stale-pruner cleans it up, but graceful is better than racy. }
initialization

finalization
{$IFDEF AUTOPILOT}
  if GWorker <> NIL
  then StopBridge;
  if GLock <> NIL
  then FreeAndNil(GLock);
{$ENDIF}




end.
