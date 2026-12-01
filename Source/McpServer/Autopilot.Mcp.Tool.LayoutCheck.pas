unit Autopilot.Mcp.Tool.LayoutCheck;

{=============================================================================================================
   2026.12.01
   www.GabrielMoraru.com
--------------------------------------------------------------------------------------------------------------
   - MCP tool: layout_check
   - Shows on a 96 PPI screen what a VCL form looks like at 150 % and 200 % Windows scale.
     The bridge scales the form with TCustomForm.ScaleForPPI, the routine VCL calls when a form moves to a monitor with another scale.
   - form (a form name, or * for every named form) without ppi: checks at 96, 144 and 192 PPI and answers the faults that 144/192 add
     (a control outside its parent, two visible siblings that overlap, a caption larger than its control). The form gets its start size back.
   - form + ppi: scales that one form to ppi and leaves it there, so a screenshot shows it; ppi 96 scales it back.
   - VCL targets only; an FMX target answers -32005.
   - Runs in Autopilot.Mcp.exe (Windows PC-side MCP server).
=============================================================================================================}

interface

uses
  System.SysUtils, System.JSON,
  MCPServer.Tool.Base, MCPServer.Types,
  Autopilot.Mcp.ToolBase;

type
  TLayoutCheckParams = class
  private
    FForm: String;
    FPpi : Integer;
    FPid : Integer;
  public
    [SchemaDescription('Form name, or * for every form that has a name.')]
    property Form: String read FForm write FForm;

    [Optional]
    [SchemaDescription('Omit to check the layout at 96, 144 and 192 PPI. Give 48-480 to scale one form and leave it scaled (for a screenshot); 96 scales it back.')]
    property Ppi: Integer read FPpi write FPpi;

    [Optional]
    [SchemaDescription('Target PID. Needed only when several targets run.')]
    property Pid: Integer read FPid write FPid;
  end;

  TLayoutCheckTool = class(TMCPToolBase<TLayoutCheckParams>)
  protected
    function ExecuteWithParams(const Params: TLayoutCheckParams): String; override;
  public
    constructor Create; override;
  end;


implementation

uses
  Autopilot.Bridge.Core,
  MCPServer.Registration;


constructor TLayoutCheckTool.Create;
begin
  inherited;
  FName := 'layout_check';
  FDescription := 'VCL only. Check a form''s layout at 150 % and 200 % Windows scale (144 and 192 PPI) on a 96 PPI screen: ' + 'controls outside their parent, overlapping siblings, clipped captions. Only faults new above 96 PPI count. ' + 'With ppi: leave the form scaled for a screenshot.';
end;


function TLayoutCheckTool.ExecuteWithParams(const Params: TLayoutCheckParams): String;
var
  Args: TJSONObject;
begin
  Args := TJSONObject.Create;
  Args.AddPair('form', Params.Form);
  if Params.Ppi <> 0
  then Args.AddPair('ppi', TJSONNumber.Create(Params.Ppi));
  Result := RunCommandOnTarget(Cardinal(Params.Pid), BuildRequest(1, 'layout_check', Args, DefaultTimeoutLayoutCheckMs), DefaultTimeoutLayoutCheckMs);
end;


initialization
  TMCPRegistry.RegisterTool('layout_check',
    function: IMCPTool
    begin
      Result := TLayoutCheckTool.Create;
    end
  );


end.
