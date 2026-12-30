unit uMainForm;

interface

uses
  System.SysUtils, System.Types, System.UITypes, System.Classes, System.Variants,
  FMX.Types, FMX.Controls, FMX.Forms, FMX.Graphics, FMX.Dialogs,
  Yutani.SkiaIntro, uSkiaCatlingCommand3D, Winapi.Windows, FMX.Platform.Win;

type
  TMainForm = class(TForm)
    Timer1: TTimer;
    procedure FormCreate(Sender: TObject);
    procedure Timer1Timer(Sender: TObject);
  private
    FAlpha: Byte;
    FYutaniIntro: TYutaniSkiaIntro;
    FCatlingCommand: TSkiaCatlingCommando3D;
    procedure SetFormAlpha(AAlpha: Byte);
  public
  end;

var
  MainForm: TMainForm;

implementation
{$R *.fmx}

procedure TMainForm.SetFormAlpha(AAlpha: Byte);
var
  Wnd: HWND;
  ExStyle: LONG_PTR;
begin
  Wnd := FormToHWND(Self);
  ExStyle := GetWindowLongPtr(Wnd, GWL_EXSTYLE);
  if (ExStyle and WS_EX_LAYERED) = 0 then
    SetWindowLongPtr(Wnd, GWL_EXSTYLE, ExStyle or WS_EX_LAYERED);
  SetLayeredWindowAttributes(Wnd, 0, AAlpha, LWA_ALPHA);
end;

procedure TMainForm.FormCreate(Sender: TObject);
begin
  FAlpha := 0;
  SetFormAlpha(0);
  FYutaniIntro := TYutaniSkiaIntro.Create;
  FYutaniIntro.LogoPath := ExtractFilePath(ParamStr(0)) + 'cat.png';
  FYutaniIntro.TextString := '';
  FYutaniIntro.Start;
  Caption := 'Skia GPU Catling Command';
  Width := 1280;
  Height := 760;
  FCatlingCommand := TSkiaCatlingCommando3D.Create(Self);
  FCatlingCommand.Parent := Self;
  FCatlingCommand.Align := TAlignLayout.Client;
  FCatlingCommand.TargetFPS := 30;
 // FCatlingCommand.Active := True;
  Timer1.Enabled := True;
end;

procedure TMainForm.Timer1Timer(Sender: TObject);
begin
  if not FYutaniIntro.IntroFinished then
    Exit;
  if FAlpha = 0 then
  begin
    Left := 100;
    Top := 100;
    FAlpha := 1;
    SetFormAlpha(FAlpha);
    FCatlingCommand.Active := True;
    Application.ProcessMessages;
    Exit;
  end;
  if FAlpha < 240 then
  begin
    Inc(FAlpha, 10);
    SetFormAlpha(FAlpha);
  end
  else
  begin
    FAlpha := 255;
    SetFormAlpha(255);
    Timer1.Enabled := False;
    FCatlingCommand.SetMasterVolume(1.0);
  end;
end;

end.

