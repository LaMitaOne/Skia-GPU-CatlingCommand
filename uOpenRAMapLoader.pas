unit uOpenRAMapLoader;

{==============================================================================*
 *  OpenRA Map Loader v1.0 - Standalone .oramap & Folder Parser
 *------------------------------------------------------------------------------
 *  Module : uOpenRAMapLoader
 *  Type   : OpenRA Map Archive & Binary Tile Layer Loader
 *  Author : Lara Miriam Tamy Reschke / LamitaOne
 *------------------------------------------------------------------------------
 *  Description:
 *  This unit discovers and loads OpenRA maps from both packed .oramap ZIP
 *  archives and unpacked map directories containing map.yaml and map.bin.
 *  ListOpenRAMaps enumerates top-level archives and valid map folders sorted
 *  case-insensitively by entry name, while LoadOpenRAMap reads both files
 *  into a self-contained TOpenRAMapData record with explicit error reporting.
 *
 *  UTF-8 map.yaml metadata is parsed for Title, Tileset (uppercased),
 *  MapSize, playable Bounds, and Actors (lowercased actor Type and cell
 *  Location coordinates). Binary map.bin files (format 0x02, 21-byte header)
 *  are validated against truncated headers and tile payloads before decoding
 *  little-endian dimensions, the tile layer offset, and 3-byte tile entries
 *  (UInt16 TileID and Byte TileIndex). Falls back to full map dimensions for
 *  Bounds whenever no positive bounds rectangle is specified in map.yaml.
 *==============================================================================}


interface

uses
  System.SysUtils,
  System.Classes,
  System.IOUtils,
  System.Zip,
  System.Generics.Collections,
  System.Generics.Defaults;

type
  TOpenRATile = record
    TileID: UInt16;
    TileIndex: Byte;
  end;

  TOpenRAActor = record
    ActorType: string;
    CellX: Integer;
    CellY: Integer;
  end;

  TOpenRAMapData = record
    Title: string;
    Tileset: string;
    MapW: Integer;
    MapH: Integer;
    BoundsX: Integer;
    BoundsY: Integer;
    BoundsW: Integer;
    BoundsH: Integer;
    Tiles: TArray<TOpenRATile>;
    Actors: TArray<TOpenRAActor>;
  end;

function ListOpenRAMaps(const Folder: string): TArray<string>;
function LoadOpenRAMap(const Path: string; out Data: TOpenRAMapData; out ErrMsg: string): Boolean;

implementation

function ReadUInt16LE(const Bytes: TBytes; Offset: Integer): UInt16; inline;
begin
  Result := UInt16(Bytes[Offset]) or (UInt16(Bytes[Offset + 1]) shl 8);
end;

function ReadUInt32LE(const Bytes: TBytes; Offset: Integer): UInt32; inline;
begin
  Result :=
    UInt32(Bytes[Offset]) or
    (UInt32(Bytes[Offset + 1]) shl 8) or
    (UInt32(Bytes[Offset + 2]) shl 16) or
    (UInt32(Bytes[Offset + 3]) shl 24);
end;

function CountLeadingSpaces(const S: string): Integer;
begin
  Result := 0;
  while (Result < Length(S)) and ((S[Result + 1] = ' ') or (S[Result + 1] = #9)) do
    Inc(Result);
end;

function ParseIntList(const Raw: string; Expected: Integer; out Vals: TArray<Integer>): Boolean;
var
  Parts: TArray<string>;
  I: Integer;
begin
  Parts := Raw.Split([',']);
  SetLength(Vals, Length(Parts));
  for I := 0 to High(Parts) do
  begin
    if not TryStrToInt(Trim(Parts[I]), Vals[I]) then
      Exit(False);
  end;
  Result := Length(Vals) >= Expected;
end;

function ListOpenRAMaps(const Folder: string): TArray<string>;
var
  Found: TList<string>;
  Item: string;
begin
  Found := TList<string>.Create;
  try
    if TDirectory.Exists(Folder) then
    begin
      for Item in TDirectory.GetFiles(Folder, '*.oramap', TSearchOption.soTopDirectoryOnly) do
        Found.Add(Item);

      for Item in TDirectory.GetDirectories(Folder, '*', TSearchOption.soTopDirectoryOnly) do
      begin
        if TFile.Exists(TPath.Combine(Item, 'map.yaml')) and
           TFile.Exists(TPath.Combine(Item, 'map.bin')) then
          Found.Add(Item);
      end;
    end;

    Found.Sort(TComparer<string>.Construct(
      function(const L, R: string): Integer
      begin
        Result := CompareText(TPath.GetFileName(L), TPath.GetFileName(R));
      end));
    Result := Found.ToArray;

  finally
    Found.Free;
  end;
end;

procedure ParseMapYaml(const YamlText: string; var Data: TOpenRAMapData);
var
  Lines: TArray<string>;
  Actors: TList<TOpenRAActor>;
  InActors: Boolean;
  HasActor: Boolean;
  ActorIndent: Integer;
  CurActor: TOpenRAActor;
  Line, Trimmed, Key, Val: string;
  Indent, ColonPos: Integer;
  Nums: TArray<Integer>;

  procedure FlushActor;
  begin
    if HasActor and (CurActor.ActorType <> '') then
      Actors.Add(CurActor);
    HasActor := False;
    CurActor := Default(TOpenRAActor);
  end;
begin
  Lines := YamlText.Replace(#13#10, #10).Replace(#13, #10).Split([#10]);
  Actors := TList<TOpenRAActor>.Create;
  try
    InActors := False;
    HasActor := False;
    ActorIndent := -1;
    CurActor := Default(TOpenRAActor);

    for Line in Lines do
    begin
      Trimmed := Trim(Line);
      if (Trimmed = '') or Trimmed.StartsWith('#') then
        Continue;

      Indent := CountLeadingSpaces(Line);
      if Indent = 0 then
      begin
        FlushActor;
        InActors := SameText(Trimmed, 'Actors:');
        ActorIndent := -1;
        ColonPos := Pos(':', Trimmed);
        if ColonPos <= 0 then
          Continue;
        Key := Trim(Copy(Trimmed, 1, ColonPos - 1));
        Val := Trim(Copy(Trimmed, ColonPos + 1, MaxInt));

        if SameText(Key, 'Title') then
          Data.Title := Val
        else if SameText(Key, 'Tileset') then
          Data.Tileset := UpperCase(Val)
        else if SameText(Key, 'MapSize') and ParseIntList(Val, 2, Nums) then
        begin
          Data.MapW := Nums[0];
          Data.MapH := Nums[1];
        end
        else if SameText(Key, 'Bounds') and ParseIntList(Val, 4, Nums) then
        begin
          Data.BoundsX := Nums[0];
          Data.BoundsY := Nums[1];
          Data.BoundsW := Nums[2];
          Data.BoundsH := Nums[3];
        end;
      end
      else if InActors then
      begin
        if ActorIndent < 0 then
          ActorIndent := Indent;

        if Indent = ActorIndent then
        begin
          FlushActor;
          HasActor := True;
        end
        else if HasActor and (Indent > ActorIndent) then
        begin
          ColonPos := Pos(':', Trimmed);
          if ColonPos <= 0 then
            Continue;
          Key := Trim(Copy(Trimmed, 1, ColonPos - 1));
          Val := Trim(Copy(Trimmed, ColonPos + 1, MaxInt));
          if SameText(Key, 'Type') then
            CurActor.ActorType := LowerCase(Val)
          else if SameText(Key, 'Location') and ParseIntList(Val, 2, Nums) then
          begin
            CurActor.CellX := Nums[0];
            CurActor.CellY := Nums[1];
          end;
        end;
      end;
    end;

    FlushActor;
    Data.Actors := Actors.ToArray;
  finally
    Actors.Free;
  end;
end;


function ParseMapBin(const BinBytes: TBytes; var Data: TOpenRAMapData; out ErrMsg: string): Boolean;
const
  HEADER_SIZE = 21;
var
  Fmt: Byte;
  W, H: UInt16;
  TilesOffset: UInt32;
  CellCount, I, PosByte: Integer;
begin
  Result := False;
  if Length(BinBytes) < HEADER_SIZE then
  begin
    ErrMsg := 'map.bin header is truncated';
    Exit;
  end;

  Fmt := BinBytes[0];
  if Fmt <> $02 then
  begin
    ErrMsg := Format('Unsupported map.bin format: 0x%.2x', [Fmt]);
    Exit;
  end;

  W := ReadUInt16LE(BinBytes, 1);
  H := ReadUInt16LE(BinBytes, 3);
  TilesOffset := ReadUInt32LE(BinBytes, 5);

  if (W = 0) or (H = 0) then
  begin
    ErrMsg := 'map.bin dimensions are zero';
    Exit;
  end;

  CellCount := Integer(W) * Integer(H);
  if Int64(TilesOffset) + Int64(CellCount) * 3 > Length(BinBytes) then
  begin
    ErrMsg := 'map.bin tile layer is truncated';
    Exit;
  end;

  Data.MapW := W;
  Data.MapH := H;
  { Clamp the playable Bounds rectangle into the real map dimensions: the
    yaml rectangle may start at a negative offset or extend past the edges,
    so every edge is clamped before anything samples tiles out of it. A
    non-positive size after clamping falls back to the full map. }
  if Data.BoundsX < 0 then
    Data.BoundsX := 0;
  if Data.BoundsX > Integer(W) - 1 then
    Data.BoundsX := Integer(W) - 1;
  if Data.BoundsY < 0 then
    Data.BoundsY := 0;
  if Data.BoundsY > Integer(H) - 1 then
    Data.BoundsY := Integer(H) - 1;
  if Data.BoundsW < 0 then
    Data.BoundsW := 0;
  if Data.BoundsW > Integer(W) - Data.BoundsX then
    Data.BoundsW := Integer(W) - Data.BoundsX;
  if Data.BoundsH < 0 then
    Data.BoundsH := 0;
  if Data.BoundsH > Integer(H) - Data.BoundsY then
    Data.BoundsH := Integer(H) - Data.BoundsY;
  if (Data.BoundsW <= 0) or (Data.BoundsH <= 0) then
  begin
    Data.BoundsX := 0;
    Data.BoundsY := 0;
    Data.BoundsW := W;
    Data.BoundsH := H;
  end;

  SetLength(Data.Tiles, CellCount);
  PosByte := Integer(TilesOffset);
  for I := 0 to CellCount - 1 do
  begin
    Data.Tiles[I].TileID := ReadUInt16LE(BinBytes, PosByte);
    Data.Tiles[I].TileIndex := BinBytes[PosByte + 2];
    Inc(PosByte, 3);
  end;
  Result := True;
end;

function LoadOpenRAMap(const Path: string; out Data: TOpenRAMapData; out ErrMsg: string): Boolean;
var
  Zip: TZipFile;
  YamlBytes, BinBytes: TBytes;
  YamlText: string;
  YamlFile, BinFile: string;
begin
  Result := False;
  ErrMsg := '';
  Data := Default(TOpenRAMapData);

  try
    if TDirectory.Exists(Path) then
    begin
      YamlFile := TPath.Combine(Path, 'map.yaml');
      BinFile := TPath.Combine(Path, 'map.bin');
      if (not TFile.Exists(YamlFile)) or (not TFile.Exists(BinFile)) then
      begin
        ErrMsg := 'Folder does not contain map.yaml and map.bin';
        Exit;
      end;
      YamlBytes := TFile.ReadAllBytes(YamlFile);
      BinBytes := TFile.ReadAllBytes(BinFile);
    end
    else if TFile.Exists(Path) then
    begin
      Zip := TZipFile.Create;
      try
        Zip.Open(Path, zmRead);
        if (Zip.IndexOf('map.yaml') < 0) or (Zip.IndexOf('map.bin') < 0) then
        begin
          ErrMsg := 'Archive does not contain map.yaml and map.bin';
          Exit;
        end;
        Zip.Read('map.yaml', YamlBytes);
        Zip.Read('map.bin', BinBytes);
      finally
        Zip.Free;
      end;
    end
    else
    begin
      ErrMsg := 'Map path does not exist';
      Exit;
    end;

    YamlText := TEncoding.UTF8.GetString(YamlBytes);
    ParseMapYaml(YamlText, Data);
    Result := ParseMapBin(BinBytes, Data, ErrMsg);
  except
    on E: Exception do
    begin
      ErrMsg := E.Message;
      Result := False;
    end;
  end;
end;

end.
