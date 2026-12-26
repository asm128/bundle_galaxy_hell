param([Parameter(Mandatory=$true)][string]$Repo,[Parameter(Mandatory=$true)][string]$Base,[Parameter(Mandatory=$true)][string]$MapFile)
$ErrorActionPreference='Stop'
$exp=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
$types=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
$rows=Import-Csv -LiteralPath $MapFile
foreach($row in $rows){if($row.Kind -ceq 'Modifier'){$exp.Add($row.New,$row.Old)}elseif($row.Kind -ceq 'Type'){$types.Add($row.Old,$row.New)}}
foreach($row in $rows){if($row.Kind -ceq 'Legacy'){$exp.Add($row.Old,$exp[$row.New])}}
$token=[regex]::new('(?<literal>//.*|/\*[\s\S]*?\*/|(?:u8|u|U|L)?R"(?<delimiter>[^ ()\\\r\n\t]{0,16})\([\s\S]*?\)\k<delimiter>"|(?:u8|u|U|L)?"(?:\\.|[^"\\])*"|(?:u8|u|U|L)?''(?:\\.|[^''\\])*'')|(?<attr>\[\[\s*nodiscard\s*\]\])|(?<id>[A-Za-z_]\w*)|[^\s]')
function Normalize([string]$s){
 $parts=[Collections.Generic.List[string]]::new()
 foreach($m in $token.Matches($s)){
   $v=$m.Value
   if($m.Groups['literal'].Success){foreach($old in $types.Keys){$v=[regex]::Replace($v,'(?<![A-Za-z_0-9])'+[regex]::Escape($old)+'(?![A-Za-z_0-9])',$types[$old])};$parts.Add($v);continue}
   if($m.Groups['attr'].Success){$parts.Add('[[nodiscard]]');continue}
   if($types.ContainsKey($v)){$parts.Add($types[$v]);continue}
   if($exp.ContainsKey($v)){foreach($w in $exp[$v].Split(' ')){$parts.Add($w)};continue}
   $parts.Add($v)
 }
 return [string]::Join([char]31,$parts)
}
$removed=[Collections.Generic.List[string]]::new();$added=[Collections.Generic.List[string]]::new();$file='';$oldAt=0;$newAt=0;$script:exceptionCount=0;$script:approved=0
function Flush-Hunk {
 $i=0;$j=0
 $a=@($removed|ForEach-Object{Normalize $_});$b=@($added|ForEach-Object{Normalize $_})
 while($i -lt $a.Count -or $j -lt $b.Count){
  if($i -lt $a.Count -and $j -lt $b.Count -and $a[$i] -ceq $b[$j]){$script:approved++;$i++;$j++;continue}
  if($j -lt $b.Count -and ($i -ge $a.Count -or ($j+1 -lt $b.Count -and $a[$i] -ceq $b[$j+1]))){"$file`:$($newAt+$j) + $($added[$j])";$script:exceptionCount++;$j++;continue}
  if($i -lt $a.Count -and ($j -ge $b.Count -or ($i+1 -lt $a.Count -and $a[$i+1] -ceq $b[$j]))){"$file`:$($oldAt+$i) - $($removed[$i])";$script:exceptionCount++;$i++;continue}
  if($i -lt $a.Count){"$file`:$($oldAt+$i) - $($removed[$i])";$script:exceptionCount++;$i++};if($j -lt $b.Count){"$file`:$($newAt+$j) + $($added[$j])";$script:exceptionCount++;$j++}
 }
 $removed.Clear();$added.Clear()
}
foreach($l in @(git -C $Repo -c core.quotePath=false diff --no-color --no-ext-diff --no-renames --unified=0 $Base --)){
 if($l.StartsWith('diff --git ')){Flush-Hunk;$file='';continue}
 if($l.StartsWith('+++ b/')){$file=$l.Substring(6).TrimEnd([char]9);continue}
 if($l.StartsWith('--- a/')){continue}
 if($l -match '^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@'){Flush-Hunk;$oldAt=[int]$Matches[1];$newAt=[int]$Matches[2];continue}
 if($l -match '^(?:Binary files |old mode|new mode|new file mode|deleted file mode)'){"OTHER: $l";$script:exceptionCount++;continue}
 if($l.StartsWith('-')){$removed.Add($l.Substring(1));continue};if($l.StartsWith('+')){$added.Add($l.Substring(1));continue}
}
Flush-Hunk
foreach($f in @(git -C $Repo ls-files --others --exclude-standard)){"UNTRACKED: $f";$script:exceptionCount++}
"Equivalent renamed lines hidden: $script:approved";"Other changed lines: $script:exceptionCount"
if($script:exceptionCount){exit 1};exit 0