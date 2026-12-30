program CatlingCommand;

uses
  System.StartUpCopy,
  FMX.Forms,
  FMX.Skia,
  uMainForm in 'uMainForm.pas' {MainForm},
  uSkiaCatlingCommand3DShaders in 'uSkiaCatlingCommand3DShaders.pas',
  uSkiaCatlingCommand3D in 'uSkiaCatlingCommand3D.pas',
  uSkiaCatlingCommandGame in 'uSkiaCatlingCommandGame.pas',
  uOpenRAMapLoader in 'uOpenRAMapLoader.pas',
  Yutani.Audio in 'Yutani.Audio.pas',
  Yutani.MeshLoader in 'Yutani.MeshLoader.pas',
  Yutani.SkiaIntro in 'Yutani.SkiaIntro.pas';

{$R *.res}

begin
  GlobalUseSkia := True;
  Application.Initialize;
  Application.CreateForm(TMainForm, MainForm);
  Application.Run;
end.
