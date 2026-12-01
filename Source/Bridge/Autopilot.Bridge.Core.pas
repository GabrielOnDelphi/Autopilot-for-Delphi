unit Autopilot.Bridge.Core;

{=============================================================================================================
   2026.11.21
   www.GabrielMoraru.com
--------------------------------------------------------------------------------------------------------------
   - Shared protocol types and wire-framing helpers for the Autopilot bridge (all platforms)
   - Stdlib-only: no VCL, no FMX, no LightSaber — usable by both the pipe and socket transports
   - Defines TBridgeRequest, TBridgeResponse, TBridgeDispatcher, TBridgeWire, and JSON-RPC error codes
   - The screenshot argument and scale-size helpers that the VCL and FMX bridges share
   - The list_tree filter helpers (form, formsOnly) that the VCL and FMX bridges share
   - KeyNameToVk, the key-name table of send_keys that the VCL and FMX bridges share
   - How the bridge links your app to the AI: the book "Delphi in All Its Glory" Part 5, "AI-Assisted Development for Delphi", chapter "We Need a Hero - Enter Autopilot for Delphi", sections "The Bridge" and "How it Works?".
     https://gabrielmoraru.com/the-delphi-in-all-its-glory-book-5-ai-assisted-development-for-delphi/
=============================================================================================================}

interface

uses
  System.SysUtils, System.Classes, System.JSON, System.TypInfo;

const
  ProtocolVersion = 1;
  BridgeVersion   = '3.8.0';

  { Licence terms: the LICENSE file at LicenseURL.
    The texts only link to it and never say what it allows, so the licence can change without a change here.
    The bridge exists only in AUTOPILOT (debug) builds, so these reminders reach the developer, never an end user. }
  LicenseURL  = 'https://github.com/GabrielOnDelphi/Autopilot-for-Delphi/blob/main/LICENSE';
  LicenseHint = 'Autopilot for Delphi - license: ' + LicenseURL;

  { The product pages on the website. }
  HomePageURL = 'https://gabrielmoraru.com/my-delphi-code/autopilot-for-delphi/';
  WhatsNewURL = 'https://gabrielmoraru.com/my-delphi-code/autopilot-for-delphi-whats-new/';
  BookURL     = 'https://gabrielmoraru.com/the-delphi-in-all-its-glory-book-5-ai-assisted-development-for-delphi/';

  { Per-command timeout defaults (ms).
    The MCP server can override them per call with the optional timeoutMs field of the request. }
  DefaultTimeoutListMs       = 2000;
  DefaultTimeoutClickMs      = 5000;
  DefaultTimeoutScreenshotMs = 30000;
  DefaultTimeoutLayoutCheckMs = 30000;   // layout_check scales every form it checks twice and back

  { Grace added on top of the per-command timeout to form the MCP-side I/O deadline.
    The bridge worker itself answers ErrMainThreadBlocked at ~timeoutMs, so the MCP client must wait LONGER than that before declaring the target dead - a deadline equal to the command timeout would race the worker's own -32004 response. }
  IoDeadlineGraceMs = 2000;

  // JSON-RPC custom error codes. Same numbers used on both sides of the pipe.
  ErrNotFound            = -32001;
  ErrAmbiguousPath       = -32002;
  ErrControlDisabled     = -32003;
  ErrMainThreadBlocked   = -32004;
  ErrUnsupportedAction   = -32005;
  ErrRttiPropertyMissing = -32006;
  ErrProtocolMismatch    = -32097;
  ErrTargetNotResponding = -32098;
  ErrTargetNotRunning    = -32099;
  ErrInvalidRequest      = -32600;
  ErrInternalError       = -32603;

type
  { Raised by the MCP server's pipe and socket clients when the I/O deadline expires AFTER a connection was established: the target accepted the connection but stopped servicing the wire (typical case: the whole target is frozen on an IDE breakpoint, so even its worker thread is suspended).
    Also raised BEFORE any connection, when the target's pipe stays busy (ERROR_PIPE_BUSY, 231) for the whole connect retry window (the pipe client's open loop).
    The MCP server catches this and emits the ErrTargetNotResponding envelope. }
  ETargetNotResponding = class(Exception);

  { Raised on the MCP side when no target can be reached at all: no discovery file, no target with the requested pid, or nothing listening on the adb-forwarded port.
    The MCP server catches this and emits the ErrTargetNotRunning envelope, which carries the bridge-wiring steps. }
  ETargetNotRunning = class(Exception);

  { Owned-result record returned by the main-thread dispatcher.
    Caller frees ResultJson / ErrorMessage strings normally; the JSON is owned. }
  TBridgeResponse = record
    Id           : Int64;
    Ok           : Boolean;
    ResultJson   : TJSONObject;   // when Ok=TRUE, the result body. Bridge owns it; serializer frees.
    ErrorCode    : Integer;       // when Ok=FALSE
    ErrorMessage : String;        // when Ok=FALSE
    ErrorData    : TJSONObject;   // optional, when Ok=FALSE — JSON-RPC error.data. Bridge owns; serializer frees.
  end;

  // Parsed request as the worker thread sees it before handing off to the dispatcher.
  TBridgeRequest = record
    Id        : Int64;
    Cmd       : String;
    Args      : TJSONObject;       // weak reference into the parsed root; do not free here
    TimeoutMs : Cardinal;          // 0 = caller didn't specify, use per-command default
  end;

  { Signature the worker thread calls (already on the main thread) to do the actual work.
    Implementations live in Autopilot.Bridge.Vcl (VCL) and Autopilot.Bridge.Fmx (FMX). }
  TBridgeDispatcher = reference to function(const Req: TBridgeRequest): TBridgeResponse;

  { Wire framing helpers — 4-byte little-endian length + UTF-8 payload.
    Exposed here (rather than buried in NamedPipe) so the test suite can reuse them. }
  TBridgeWire = class
  public
    { Read one length-prefixed UTF-8 frame from the stream.
      Blocks until full frame arrives.
      Returns FALSE on EOF/broken pipe (so caller can recycle the connection).
      On success, S contains the decoded UTF-8 JSON payload (no trailing newline). }
    class function TryReadFrame(AStream: TStream; OUT S: String): Boolean; static;

    { Write one length-prefixed UTF-8 frame to the stream.
      Raises on I/O failure. }
    class procedure WriteFrame(AStream: TStream; const S: String); static;

    { Same frame as WriteFrame, but returns FALSE instead of raising when the stream accepts no more bytes (the client closed the connection).
      The bridge worker uses this: a raise there, even a caught one, stops a debugger that halts on language exceptions, and with it the whole app. }
    class function TryWriteFrame(AStream: TStream; const S: String): Boolean; static;
  end;

  { Build a hello frame (target-side handshake).
    Caller owns the returned object. }
  function BuildHelloJson(const AExeName: String; APid: Cardinal): TJSONObject;

  { Parse a top-level frame into a TBridgeRequest.
    Caller owns ARoot (must not be freed until the response is built — Req.Args is a weak reference into it).
    Returns FALSE if the frame doesn't look like a valid request (id/cmd missing). }
  function TryParseRequest(ARoot: TJSONObject; OUT Req: TBridgeRequest): Boolean;

  { Build a response frame as a JSON string ready for WriteFrame.
    Consumes Resp.ResultJson (frees it after serialization) so callers don't have to track ownership. }
  function SerializeResponse(var Resp: TBridgeResponse): String;

  { Parse a JSON value as an Int64 WITHOUT raising.
    TRUE only when AVal is a TJSONNumber whose text is a valid integer; FALSE for nil / non-number / fractional / out-of-range.
    Use for caller-supplied numeric args so a malformed value lands in ErrInvalidRequest instead of escaping as the EConvertError that TJSONNumber.AsInt64 (= StrToInt64) would raise. }
  function TryJsonInt64(AVal: TJSONValue; OUT AOut: Int64): Boolean;

  { Reads the optional arguments of the screenshot command, shared by the VCL and FMX bridges.
    APath: args.path ('' when absent).
    AMaxWidth: args.maxWidth (0 when absent = no scaling; a value above High(Integer) becomes High(Integer)).
    FALSE, with AError set, for a path that is not a string or a maxWidth that is not a whole number >= 0: the caller answers ErrInvalidRequest. }
  function TryParseScreenshotArgs(AArgs: TJSONObject; OUT APath: String; OUT AMaxWidth: Integer; OUT AError: String): Boolean;

  { Reads the optional arguments of the list_tree command, shared by the VCL and FMX bridges.
    AForm: args.form ('' when absent or empty = every form). AFormsOnly: args.formsOnly (FALSE when absent).
    APath: args.path ('' when absent or empty = no subtree filter).
    FALSE, with AError set, for a form or path that is not a string or a formsOnly that is not a JSON Boolean: the caller answers ErrInvalidRequest. }
  function TryParseListTreeArgs(AArgs: TJSONObject; OUT AForm: String; OUT AFormsOnly: Boolean; OUT APath: String; OUT AError: String): Boolean;

  { Reads the optional args.x and args.y of list_tree: a point in the client area of the form named by args.form (AForm, as TryParseListTreeArgs read it), in the pixels of an unscaled, uncropped screenshot of that form.
    AHasPoint is FALSE when both are absent.
    FALSE, with AError set, when only one of them is given, when one is not a whole number in the Integer range, or when AForm is empty: the caller answers ErrInvalidRequest. }
  function TryParseListTreePointArgs(AArgs: TJSONObject; const AForm: String; OUT AHasPoint: Boolean; OUT AX, AY: Integer; OUT AError: String): Boolean;

  { The text of the ErrNotFound answer of list_tree for a point outside the client area (AWidth x AHeight) of the form AFormName. }
  function ListTreePointOutsideText(const AFormName: String; AX, AY, AWidth, AHeight: Integer): String;

  { Reads the optional args.index of set_checked and read_property (one item of a VCL TCheckListBox), shared by the VCL and FMX bridges.
    AHasIndex is FALSE when the argument is absent.
    FALSE, with AError set, for an index that is not a whole number in the Integer range: the caller answers ErrInvalidRequest.
    The range of the item list is checked by the caller, which knows the item count. }
  function TryParseItemIndexArg(AArgs: TJSONObject; const ACmd: String; OUT AHasIndex: Boolean; OUT AIndex: Integer; OUT AError: String): Boolean;

  { Checks the form filter of list_tree against the names of the forms that exist (AFormNames, empty names included).
    TRUE when AForm is '' or matches a name case-insensitively.
    FALSE, with AError set to the text of the ErrNotFound answer, which names the forms that exist (at most ListTreeFormNamesCap). }
  function CheckListTreeFormFilter(const AForm: String; const AFormNames: TArray<String>; OUT AError: String): Boolean;

  { The size of an AWidth x AHeight image scaled down to exactly AMaxWidth pixels wide, aspect ratio kept (height rounded, at least 1).
    FALSE, with the size unchanged, when AMaxWidth is 0 or not smaller than AWidth: an image is never scaled up. }
  function ScreenshotScaledSize(AWidth, AHeight, AMaxWidth: Integer; OUT ANewWidth, ANewHeight: Integer): Boolean;

  { Maps a key name of the send_keys argument keys (case-insensitive) to its virtual-key code. 0 = unknown name.
    The one copy, shared by the VCL and FMX bridges. }
  function KeyNameToVk(const AName: String): Word;

  { The text read_property gives for an event property (kind 'event'), shared by the VCL and FMX bridges.
    AMethod.Code = NIL (no handler): '' and AUnit ''.
    A published method: '<ClassName>.<MethodName>', AUnit = the unit of the class that DECLARES it, so for an inherited form the AI opens the base form's .pas.
    A method that is not published (assigned in code to a private method): '(unpublished method of <ClassName of Data>)', AUnit = that class's unit.
    AMethod.Data = NIL (a plain routine put into a TMethod): '(routine without an instance)', AUnit ''.
    AMethod.Data must be an object; a class-method handler (Data = a class reference) is not supported. }
  function DescribeEventHandler(const AMethod: TMethod; OUT AUnit: String): String;

  { The tail set_property adds to a wrong enumeration value or set element, shared by the VCL and FMX bridges: '; allowed: a, b, c'.
    ATypeInfo: an enumeration, or a set (then its element type is listed).
    At most AllowedNamesCap names, then ', ... (<N> in all)'.
    '' when there are no names to list: a set of Byte or Char, an enumeration whose base type has a negative MinValue (GetEnumName answers 'True'/'False' there). }
  function AllowedNamesText(ATypeInfo: PTypeInfo): String;

  { TRUE when AClass is Vcl.Edge.TCustomEdgeBrowser or inherits from it (TEdgeBrowser).
    Its public Text runs 'document.body.innerText' in the page and waits on the main thread until the page answers (Vcl.Edge.pas, TCustomEdgeBrowser.GetText and ExecuteScript), so list_tree does not read it.
    The test compares class names along ClassParent, so the bridge does not link Vcl.Edge and the WebView2 units into an app that has no browser. }
  function IsEdgeBrowserClass(AClass: TClass): Boolean;

const
  AllowedNamesCap = 50;
  ListTreeFormNamesCap = 100;


implementation

uses
  System.UITypes;



{ TBridgeWire ------------------------------------------------------------- }

{ Read exactly ACount bytes from the stream.
  Loops on short reads, which are legal on a byte-mode named pipe even with PIPE_WAIT: ReadFile returns as soon as the writer's WriteFile completes, even if fewer bytes than requested arrived.
  Returns FALSE on the first zero-byte read (EOF or broken pipe). }
function ReadFully(AStream: TStream; var Buf; ACount: Integer): Boolean;
var
  Total, Got: Integer;
  P: PByte;
begin
  P := PByte(@Buf);
  Total := 0;
  while Total < ACount do
    begin
      Got := AStream.Read(P[Total], ACount - Total);
      if Got <= 0 then exit(FALSE);
      Inc(Total, Got);
    end;
  Result := TRUE;
end;


class function TBridgeWire.TryReadFrame(AStream: TStream; OUT S: String): Boolean;
var
  Len: UInt32;
  Buf: TBytes;
begin
  Result := FALSE;
  S := '';
  // First 4 bytes: little-endian length.
  if not ReadFully(AStream, Len, SizeOf(Len)) then exit;

  { A frame over 64 MiB is almost certainly a protocol bug, not a real payload.
    Raise the cap only if a real payload, such as a large screenshot, ever needs more. }
  if Len > 64 * 1024 * 1024
  then raise EReadError.Create('Bridge: refused absurd frame length ' + IntToStr(Len));

  if Len = 0 then
    begin
      Result := TRUE;
      exit;
    end;

  SetLength(Buf, Len);
  if not ReadFully(AStream, Buf[0], Integer(Len)) then exit;

  S := TEncoding.UTF8.GetString(Buf);
  Result := TRUE;
end;


class procedure TBridgeWire.WriteFrame(AStream: TStream; const S: String);
var
  Buf: TBytes;
  Len: UInt32;
begin
  Buf := TEncoding.UTF8.GetBytes(S);
  Len := Length(Buf);
  AStream.WriteBuffer(Len, SizeOf(Len));
  if Len > 0
  then AStream.WriteBuffer(Buf[0], Len);
end;


{ Write exactly ACount bytes.
  Loops on short writes like TStream.WriteBuffer, but returns FALSE where WriteBuffer calls WriteError: when Write returns <= 0.
  THandleStream.Write never raises: FileWrite failing (broken pipe, closed socket) comes back as 0 bytes. }
function WriteFully(AStream: TStream; const Buf; ACount: Integer): Boolean;
var
  Total, Put: Integer;
  P: PByte;
begin
  P := PByte(@Buf);
  Total := 0;
  while Total < ACount do
    begin
      Put := AStream.Write(P[Total], ACount - Total);
      if Put <= 0 then exit(FALSE);
      Inc(Total, Put);
    end;
  Result := TRUE;
end;


class function TBridgeWire.TryWriteFrame(AStream: TStream; const S: String): Boolean;
var
  Buf: TBytes;
  Len: UInt32;
begin
  Buf := TEncoding.UTF8.GetBytes(S);
  Len := Length(Buf);
  Result := WriteFully(AStream, Len, SizeOf(Len));
  if Result and (Len > 0)
  then Result := WriteFully(AStream, Buf[0], Integer(Len));
end;


{ Unit-level helpers ------------------------------------------------------ }

function BuildHelloJson(const AExeName: String; APid: Cardinal): TJSONObject;
var
  Hello: TJSONObject;
begin
  Hello := TJSONObject.Create;
  Hello.AddPair('protocolVersion', TJSONNumber.Create(ProtocolVersion));
  Hello.AddPair('bridgeVersion',   BridgeVersion);
  Hello.AddPair('pid',             TJSONNumber.Create(APid));
  Hello.AddPair('exe',             AExeName);
  Result := TJSONObject.Create;
  Result.AddPair('hello', Hello);
end;


function TryJsonInt64(AVal: TJSONValue; OUT AOut: Int64): Boolean;
begin
  AOut := 0;
  Result := (AVal is TJSONNumber) and TryStrToInt64(TJSONNumber(AVal).Value, AOut);
end;


function TryParseScreenshotArgs(AArgs: TJSONObject; OUT APath: String; OUT AMaxWidth: Integer; OUT AError: String): Boolean;
var
  V: TJSONValue;
  N: Int64;
begin
  APath := '';
  AMaxWidth := 0;
  AError := '';
  if AArgs = NIL then EXIT(TRUE);

  V := AArgs.GetValue('path');
  if V <> NIL then
    begin
      if not (V is TJSONString) then
        begin
          AError := 'screenshot args.path must be a string';
          EXIT(FALSE);
        end;
      APath := TJSONString(V).Value;
    end;

  V := AArgs.GetValue('maxWidth');
  if V <> NIL then
    begin
      if not TryJsonInt64(V, N) or (N < 0) then
        begin
          AError := 'screenshot args.maxWidth must be a whole number >= 0 (got ' + V.ToJSON + ')';
          EXIT(FALSE);
        end;
      if N > High(Integer)
      then AMaxWidth := High(Integer)
      else AMaxWidth := Integer(N);
    end;
  Result := TRUE;
end;


function TryParseListTreeArgs(AArgs: TJSONObject; OUT AForm: String; OUT AFormsOnly: Boolean; OUT APath: String; OUT AError: String): Boolean;
var
  V: TJSONValue;
begin
  AForm := '';
  AFormsOnly := FALSE;
  APath := '';
  AError := '';
  if AArgs = NIL then EXIT(TRUE);

  V := AArgs.GetValue('form');
  if V <> NIL then
    begin
      if not (V is TJSONString) or (V is TJSONNumber) then   // up to Delphi 12 TJSONNumber descends from TJSONString
        begin
          AError := 'list_tree args.form must be a string (got ' + V.ToJSON + ')';
          EXIT(FALSE);
        end;
      AForm := TJSONString(V).Value;
    end;

  V := AArgs.GetValue('formsOnly');
  if V <> NIL then
    begin
      if not (V is TJSONBool) then
        begin
          AError := 'list_tree args.formsOnly must be true or false (got ' + V.ToJSON + ')';
          EXIT(FALSE);
        end;
      AFormsOnly := TJSONBool(V).AsBoolean;
    end;

  V := AArgs.GetValue('path');
  if V <> NIL then
    begin
      if not (V is TJSONString) or (V is TJSONNumber) then   // up to Delphi 12 TJSONNumber descends from TJSONString
        begin
          AError := 'list_tree args.path must be a string (got ' + V.ToJSON + ')';
          EXIT(FALSE);
        end;
      APath := TJSONString(V).Value;
    end;
  Result := TRUE;
end;


function TryParseListTreePointArgs(AArgs: TJSONObject; const AForm: String; OUT AHasPoint: Boolean; OUT AX, AY: Integer; OUT AError: String): Boolean;
var
  VX, VY: TJSONValue;
  N: Int64;
begin
  AHasPoint := FALSE;
  AX := 0;
  AY := 0;
  AError := '';
  if AArgs = NIL then EXIT(TRUE);
  VX := AArgs.GetValue('x');
  VY := AArgs.GetValue('y');
  if (VX = NIL) and (VY = NIL) then EXIT(TRUE);

  if (VX = NIL) or (VY = NIL) then
    begin
      AError := 'list_tree args.x and args.y must be given together';
      EXIT(FALSE);
    end;
  if not TryJsonInt64(VX, N) or (N < Low(Integer)) or (N > High(Integer)) then
    begin
      AError := 'list_tree args.x must be a whole number (got ' + VX.ToJSON + ')';
      EXIT(FALSE);
    end;
  AX := Integer(N);
  if not TryJsonInt64(VY, N) or (N < Low(Integer)) or (N > High(Integer)) then
    begin
      AError := 'list_tree args.y must be a whole number (got ' + VY.ToJSON + ')';
      EXIT(FALSE);
    end;
  AY := Integer(N);
  if AForm = '' then
    begin
      AError := 'list_tree args.x and args.y need args.form: the point is in the client area of that form';
      EXIT(FALSE);
    end;
  AHasPoint := TRUE;
  Result := TRUE;
end;


function ListTreePointOutsideText(const AFormName: String; AX, AY, AWidth, AHeight: Integer): String;
begin
  Result := 'list_tree: the point x=' + IntToStr(AX) + ', y=' + IntToStr(AY) + ' lies outside the client area of ' + AFormName
          + ' (' + IntToStr(AWidth) + ' x ' + IntToStr(AHeight) + ': x from 0 to ' + IntToStr(AWidth - 1) + ', y from 0 to ' + IntToStr(AHeight - 1) + ')';
end;


function TryParseItemIndexArg(AArgs: TJSONObject; const ACmd: String; OUT AHasIndex: Boolean; OUT AIndex: Integer; OUT AError: String): Boolean;
var
  V: TJSONValue;
  N: Int64;
begin
  AHasIndex := FALSE;
  AIndex := -1;
  AError := '';
  if AArgs = NIL then EXIT(TRUE);
  V := AArgs.GetValue('index');
  if V = NIL then EXIT(TRUE);
  if not TryJsonInt64(V, N) or (N < Low(Integer)) or (N > High(Integer)) then
    begin
      AError := ACmd + ' args.index must be a whole number (got ' + V.ToJSON + ')';
      EXIT(FALSE);
    end;
  AHasIndex := TRUE;
  AIndex := Integer(N);
  Result := TRUE;
end;


function CheckListTreeFormFilter(const AForm: String; const AFormNames: TArray<String>; OUT AError: String): Boolean;
var
  i, Listed: Integer;
  Names: String;
begin
  AError := '';
  if AForm = '' then EXIT(TRUE);
  for i := 0 to High(AFormNames) do
    if SameText(AFormNames[i], AForm) then EXIT(TRUE);

  // A form with an empty name cannot be asked for by name, so it is not listed.
  Names := '';
  Listed := 0;
  for i := 0 to High(AFormNames) do
    if AFormNames[i] <> '' then
      begin
        if Listed = ListTreeFormNamesCap then
          begin
            Names := Names + ', ... (' + IntToStr(Length(AFormNames)) + ' forms in all)';
            Break;
          end;
        if Listed > 0
        then Names := Names + ', ';
        Names := Names + AFormNames[i];
        Inc(Listed);
      end;
  if Names = ''
  then Names := '(none with a name)';
  AError := 'list_tree: no form named "' + AForm + '". Forms: ' + Names;
  Result := FALSE;
end;


function ScreenshotScaledSize(AWidth, AHeight, AMaxWidth: Integer; OUT ANewWidth, ANewHeight: Integer): Boolean;
begin
  ANewWidth  := AWidth;
  ANewHeight := AHeight;
  if (AMaxWidth <= 0) or (AWidth <= AMaxWidth) or (AHeight <= 0) then EXIT(FALSE);
  ANewWidth  := AMaxWidth;
  ANewHeight := Integer((Int64(AHeight) * AMaxWidth + AWidth div 2) div AWidth);
  if ANewHeight < 1
  then ANewHeight := 1;
  Result := TRUE;
end;


function KeyNameToVk(const AName: String): Word;
var
  N: String;
  FNum: Integer;
begin
  N := UpperCase(AName);
  if (Length(N) = 1) and CharInSet(N[1], ['A'..'Z', '0'..'9']) then exit(Ord(N[1]));    // vkA..vkZ and vk0..vk9 equal the ASCII codes (System.UITypes)
  if (Length(N) in [2, 3]) and (N[1] = 'F') and TryStrToInt(Copy(N, 2, 2), FNum) and (FNum >= 1) and (FNum <= 12) then exit(vkF1 + FNum - 1);
  if N = 'ENTER'     then exit(vkReturn);
  if (N = 'ESCAPE') or (N = 'ESC') then exit(vkEscape);
  if N = 'TAB'       then exit(vkTab);
  if N = 'SPACE'     then exit(vkSpace);
  if N = 'BACKSPACE' then exit(vkBack);
  if N = 'DELETE'    then exit(vkDelete);
  if N = 'INSERT'    then exit(vkInsert);
  if N = 'HOME'      then exit(vkHome);
  if N = 'END'       then exit(vkEnd);
  if N = 'PAGEUP'    then exit(vkPrior);
  if N = 'PAGEDOWN'  then exit(vkNext);
  if N = 'UP'        then exit(vkUp);
  if N = 'DOWN'      then exit(vkDown);
  if N = 'LEFT'      then exit(vkLeft);
  if N = 'RIGHT'     then exit(vkRight);
  Result := 0;
end;


function DescribeEventHandler(const AMethod: TMethod; OUT AUnit: String): String;
var
  Cls: TClass;
  MethName: String;
begin
  AUnit := '';
  if AMethod.Code = NIL then exit('');
  if AMethod.Data = NIL then exit('(routine without an instance)');

  Cls := TObject(AMethod.Data).ClassType;
  MethName := Cls.MethodName(AMethod.Code);   // '' when the method is not in the published method table
  if MethName = '' then
    begin
      AUnit := Cls.UnitName;
      exit('(unpublished method of ' + Cls.ClassName + ')');
    end;

  { Walk up to the class that declares the method: a parent whose MethodAddress(MethName) is the same code also has it.
    A descendant that redeclares the name has a different address, so the walk stops there. }
  while (Cls.ClassParent <> NIL) and (Cls.ClassParent.MethodAddress(MethName) = AMethod.Code) do
    Cls := Cls.ClassParent;
  AUnit := Cls.UnitName;
  Result := Cls.ClassName + '.' + MethName;
end;


function AllowedNamesText(ATypeInfo: PTypeInfo): String;
var
  Data: PTypeData;
  I: Integer;
begin
  Result := '';
  if ATypeInfo = NIL then exit;
  if ATypeInfo^.Kind = tkSet then
    begin
      Data := GetTypeData(ATypeInfo);
      if Data^.CompType = NIL then exit;
      ATypeInfo := Data^.CompType^;
    end;
  if ATypeInfo^.Kind <> tkEnumeration then exit;
  Data := GetTypeData(ATypeInfo);
  if GetTypeData(Data^.BaseType^)^.MinValue < 0 then exit;   // the same test GetEnumName makes before it answers 'True'/'False'

  for I := Data^.MinValue to Data^.MaxValue do
    begin
      if I - Data^.MinValue = AllowedNamesCap then
        begin
          Result := Result + ', ... (' + IntToStr(Data^.MaxValue - Data^.MinValue + 1) + ' in all)';
          break;
        end;
      if Result <> '' then Result := Result + ', ';
      Result := Result + GetEnumName(ATypeInfo, I);
    end;
  Result := '; allowed: ' + Result;
end;


function IsEdgeBrowserClass(AClass: TClass): Boolean;
begin
  while AClass <> NIL do
    begin
      if AClass.ClassNameIs('TCustomEdgeBrowser') then EXIT(TRUE);
      AClass := AClass.ClassParent;
    end;
  Result := FALSE;
end;


function TryParseRequest(ARoot: TJSONObject; OUT Req: TBridgeRequest): Boolean;
var
  CmdVal: TJSONValue;
  ArgsVal: TJSONValue;
  Int64Val: Int64;
begin
  Result := FALSE;
  Req := Default(TBridgeRequest);

  { id must be a clean integer.
    TryJsonInt64 (not AsInt64) so a missing, non-number or fractional id fails the parse here instead of raising EConvertError up the worker loop. }
  if not TryJsonInt64(ARoot.GetValue('id'), Req.Id) then exit;

  { cmd must be a string. Use `is`, not `as`: `as` raises EInvalidCast on a non-string cmd, which ends the whole client session instead of answering ErrInvalidRequest for that frame. }
  CmdVal := ARoot.GetValue('cmd');
  if not (CmdVal is TJSONString) then exit;
  Req.Cmd := TJSONString(CmdVal).Value;

  ArgsVal := ARoot.GetValue('args');
  if ArgsVal is TJSONObject
  then Req.Args := TJSONObject(ArgsVal)
  else Req.Args := NIL;   // some commands take no args

  { timeoutMs is optional.
    An out-of-range, negative or unparseable value becomes 0 ("use the per-command default"), so one malformed value can never end the pipe session. }
  Req.TimeoutMs := 0;
  if TryJsonInt64(ARoot.GetValue('timeoutMs'), Int64Val) and (Int64Val >= 0) and (Int64Val <= Int64(High(Cardinal)))
  then Req.TimeoutMs := Cardinal(Int64Val);

  Result := TRUE;
end;


function SerializeResponse(var Resp: TBridgeResponse): String;
var
  Root, ErrObj: TJSONObject;
begin
  Root := TJSONObject.Create;
  try
    Root.AddPair('id', TJSONNumber.Create(Resp.Id));
    Root.AddPair('ok', TJSONBool.Create(Resp.Ok));
    if Resp.Ok
    then
      begin
        if Resp.ResultJson <> NIL
        then
          begin
            Root.AddPair('result', Resp.ResultJson);
            Resp.ResultJson := NIL;  // ownership transferred to Root
          end
        else Root.AddPair('result', TJSONObject.Create);  // empty {} for actions with no payload
      end
    else
      begin
        ErrObj := TJSONObject.Create;
        ErrObj.AddPair('code', TJSONNumber.Create(Resp.ErrorCode));
        ErrObj.AddPair('message', Resp.ErrorMessage);
        if Resp.ErrorData <> NIL then
          begin
            ErrObj.AddPair('data', Resp.ErrorData);
            Resp.ErrorData := NIL;  // ownership transferred to ErrObj
          end;
        Root.AddPair('error', ErrObj);
        // If caller built a ResultJson by mistake, don't leak it.
        if Resp.ResultJson <> NIL
        then FreeAndNil(Resp.ResultJson);
      end;
    Result := Root.ToJSON;
  finally
    FreeAndNil(Root);  // also frees ResultJson (now owned) and ErrObj
  end;
end;


end.
