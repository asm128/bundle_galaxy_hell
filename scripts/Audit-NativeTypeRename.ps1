[CmdletBinding()]
param([Parameter(Mandatory=$true,Position=0)][string]$Repo,[string]$Base='HEAD',[ValidateSet('gpk','llc')][string]$Namespace='gpk',[string]$MapFile=(Join-Path $PSScriptRoot 'native-type-renames.csv'))
$ErrorActionPreference='Stop'
$root=(Get-Item -LiteralPath $Repo).FullName
$allowed=@('bool','char','unsigned char','unsd char','short','short int','signed short','signed short int','unsigned short','unsigned short int','unsd short','unsd short int','int','signed','signed int','unsigned','unsigned int','unsd int','long long','long long int','signed long long','signed long long int','unsigned long long','unsigned long long int','unsd long long','unsd long long int','float','double','size_t','int8_t','uint8_t','int16_t','uint16_t','int32_t','uint32_t','int64_t','uint64_t','signed char')
$map=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
foreach($r in Import-Csv -LiteralPath $MapFile){
 if($r.Kind -cne 'Primitive' -or $allowed -cnotcontains $r.Old){throw "Non-native mapping: $($r.Old)"}
 if(!$r.$Namespace){continue}
 if($r.$Namespace -cnotmatch ('^::'+$Namespace+'::(?:b8|sc|uc|[su][0-3P]|f[23])_t$')){throw "Non-native destination: $($r.$Namespace)"}
 $map.Add($r.Old,$r.$Namespace)
}
$lex=[regex]::new('(?<protected>//[^\r\n]*|/\*[\s\S]*?\*/|(?:u8|u|U|L)?R"(?<d>[^ ()\\\r\n\t]{0,16})\([\s\S]*?\)\k<d>"|(?:u8|u|U|L)?"(?:\\[\s\S]|[^"\\\r\n])*"|(?:u8|u|U|L)?''(?:\\[\s\S]|[^''\\\r\n])*'')|(?<id>[A-Za-z_]\w*)|(?<ws>[ \t]+)|::|->|[^\r\n]')
$keys=@($map.Keys|Sort-Object Length -Descending)
$spec=@('int','short','long','signed','unsigned','unsd','char','double')
$std=@('size_t','int8_t','uint8_t','int16_t','uint16_t','int32_t','uint32_t','int64_t','uint64_t')
$counts=[Collections.Generic.Dictionary[string,int]]::new([StringComparer]::Ordinal)
function Match-Approved([string]$before,[string]$after){
 $a=@($lex.Matches($before));$i=0;$j=0;$edits=[Collections.Generic.List[string]]::new()
 while($i -lt $a.Count){
  $tok=$a[$i];$matched=$false
  if(!$tok.Groups['protected'].Success -and !$tok.Groups['ws'].Success){
   foreach($k in $keys){
    $words=$k.Split(' ');$ix=$i
    if($std -ccontains $k){
      if($ix -lt $a.Count -and $a[$ix].Value -ceq '::'){$ix++}
      if($ix+1 -lt $a.Count -and $a[$ix].Value -ceq 'std' -and $a[$ix+1].Value -ceq '::'){$ix+=2}
    }
    $prev=$i-1;while($prev -ge 0 -and $a[$prev].Groups['ws'].Success){$prev--}
    if($prev -ge 0 -and @('::','.','->') -ccontains $a[$prev].Value){continue}
    if($spec -ccontains $words[0] -and $prev -ge 0 -and $spec -ccontains $a[$prev].Value){continue}
    $ok=$true
    for($w=0;$w -lt $words.Count;$w++){
      if($w -gt 0){if($ix -ge $a.Count -or !$a[$ix].Groups['ws'].Success){$ok=$false;break};$ix++}
      if($ix -ge $a.Count -or $a[$ix].Value -cne $words[$w]){$ok=$false;break};$ix++
    }
    if(!$ok){continue}
    $next=$ix;while($next -lt $a.Count -and $a[$next].Groups['ws'].Success){$next++}
    if($spec -ccontains $words[0] -and $next -lt $a.Count -and $spec -ccontains $a[$next].Value){continue}
    $replacement=$map[$k]
    if($j+$replacement.Length -gt $after.Length -or $after.Substring($j,$replacement.Length) -cne $replacement){continue}
    $j+=$replacement.Length
    # Necessary and exact qualification shift after a replaced return type.
    if($ix+3 -lt $a.Count -and $a[$ix].Groups['ws'].Success -and $a[$ix+1].Value -ceq '::' -and $a[$ix+2].Value -ceq $Namespace -and $a[$ix+3].Value -ceq '::'){
      $ws=$a[$ix].Value
      if($after.Length -ge $j+$ws.Length+$Namespace.Length+2 -and $after.Substring($j,$ws.Length+$Namespace.Length+2) -ceq ($ws+$Namespace+'::')){$j+=$ws.Length;$ix+=2}
    }
    $edits.Add($k);$i=$ix;$matched=$true;break
   }
  }
  if($matched){continue}
  $v=$tok.Value
  if($j+$v.Length -gt $after.Length -or $after.Substring($j,$v.Length) -cne $v){return [pscustomobject]@{OK=$false;Edits=@()}}
  $j+=$v.Length;$i++
 }
 return [pscustomobject]@{OK=($j -eq $after.Length);Edits=$edits.ToArray()}
}
$lines=@(git -C $root -c core.quotePath=false diff --no-color --no-ext-diff --no-renames --unified=0 $Base --)
if($LASTEXITCODE){throw 'git diff failed'}
$file='';$old=[Collections.Generic.List[string]]::new();$new=[Collections.Generic.List[string]]::new();$oldAt=0;$newAt=0;$violations=0;$suppressed=0;$protectedCache=@{};$oldNoNl=$false;$newNoNl=$false;$lastSide=''
function Get-MultilineProtected([string]$path){
 if($protectedCache.ContainsKey($path)){return ,$protectedCache[$path]}
 $set=[Collections.Generic.HashSet[int]]::new()
 $original=@(git -C $root show ($Base+':'+$path) 2>$null)-join [char]10
 if($LASTEXITCODE -eq 0){
  foreach($m in $lex.Matches($original)){
   if($m.Groups['protected'].Success -and $m.Value.Contains([char]10)){
    $first=([regex]::Matches($original.Substring(0,$m.Index),'\n').Count)+1
    $last=$first+[regex]::Matches($m.Value,'\n').Count
    for($line=$first;$line -le $last;$line++){[void]$set.Add($line)}
   }
  }
 }
 $protectedCache[$path]=$set;return ,$set
}
function Test-Pair([int]$oi,[int]$ni){
 if($oi -ge $old.Count -or $ni -ge $new.Count){return [pscustomobject]@{OK=$false;Edits=@()}}
 if($old[$oi] -ceq $new[$ni]){return [pscustomobject]@{OK=$true;Edits=@()}}
 if($file -notmatch '\.(?:cpp|h)$' -or (Get-MultilineProtected $file).Contains($oldAt+$oi)){return [pscustomobject]@{OK=$false;Edits=@()}}
 return Match-Approved $old[$oi] $new[$ni]
}
function Flush-Hunk {
 if(!$old.Count -and !$new.Count){return}
 $i=0;$j=0
 while($i -lt $old.Count -or $j -lt $new.Count){
  $m=Test-Pair $i $j
  if($m.OK){
   if($m.Edits.Count){$script:suppressed++;foreach($k in $m.Edits){if(!$counts.ContainsKey($k)){$counts.Add($k,0)};$counts[$k]++}}
   $i++;$j++;continue
  }
  if($j -lt $new.Count -and ($new.Count-$j) -gt ($old.Count-$i) -and ($i -ge $old.Count -or (Test-Pair $i ($j+1)).OK)){
   '{0}:{1} + {2}' -f $file,($newAt+$j),$new[$j];$j++;$script:violations++;continue
  }
  if($i -lt $old.Count -and ($old.Count-$i) -gt ($new.Count-$j) -and ($j -ge $new.Count -or (Test-Pair ($i+1) $j).OK)){
   '{0}:{1} - {2}' -f $file,($oldAt+$i),$old[$i];$i++;$script:violations++;continue
  }
  if($i -lt $old.Count){'{0}:{1} - {2}' -f $file,($oldAt+$i),$old[$i];$i++}
  if($j -lt $new.Count){'{0}:{1} + {2}' -f $file,($newAt+$j),$new[$j];$j++}
  $script:violations++
 }
 if($script:oldNoNl -ne $script:newNoNl){"OTHER: $file final-newline state changed";$script:violations++};$script:oldNoNl=$false;$script:newNoNl=$false;$script:lastSide='';$old.Clear();$new.Clear()
}
foreach($l in $lines){
 if($l.StartsWith('diff --git ')){Flush-Hunk;$file='';continue}
 if(!$old.Count -and !$new.Count -and $l -match '^\+\+\+ b/(.*)$'){$file=$Matches[1].TrimEnd([char]9);continue}
 if($l -match '^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@'){Flush-Hunk;$oldAt=[int]$Matches[1];$newAt=[int]$Matches[2];continue}
 if($l.StartsWith('--- a/')){if(!$file){$file=$l.Substring(6).TrimEnd([char]9)};continue}
 if($l.StartsWith('Binary files ') -or $l -match '^(?:old mode|new mode|new file mode|deleted file mode|similarity index) '){"OTHER: $l";$violations++;continue}
 if($l -eq '\ No newline at end of file'){if($lastSide -eq '-'){$oldNoNl=$true}elseif($lastSide -eq '+'){$newNoNl=$true}else{"OTHER: $file $l";$violations++};continue}
 if($l.StartsWith('-')){$old.Add($l.Substring(1));$lastSide='-';continue}
 if($l.StartsWith('+')){$new.Add($l.Substring(1));$lastSide='+';continue}
}
Flush-Hunk
foreach($f in @(git -C $root ls-files --others --exclude-standard)){ "UNTRACKED: $f";$violations++ }
"Approved-only lines hidden: $suppressed"
"Other changes flagged: $violations"
"Approved spelling counts:"
foreach($entry in $counts.GetEnumerator()|Sort-Object Key){"$($entry.Key) -> $($map[$entry.Key]): $($entry.Value)"}
if($violations){exit 1}
exit 0
