#!/bin/bash

#{
#  "season": "Season 1 The Glorious Birth of Our Lord",
#  "word-file": "Annunciation to Mary.pdf",
#  "anaphora-file": "Anaphora pack St. James.pdf"
#}

# Instruct bash to be strict about error checking.
set -o errexit  # stop if an error happens
set -o nounset  # stop if an undefined variable is referenced
set -o pipefail # stop if any command within a pipe fails
set -o posix    # extra error checking

# We will log to stderr.  Get a copy of the stderr file descriptor.
# This will let us write logs even when we redirect stdout within the script
# for other purposes.
if [ -z "${fdLog:-}" ]; then
  exec {fdLog}>&2
fi
declare -r -x fdLog

rclone_source="${RCLONE_CONNECTION:-b2}:ololc-bucket/website/liturgy"
tempDir="$(mktemp -d)"
workDir="$(mktemp -d)"
jsonInput="$(mktemp)"

jq . >"${jsonInput}"

liturgy_assignments () {
  jq --raw-output '
     def seasonFile ($prop): 
       (
           select ( .[$prop] )
         | "\(.season)/\(.[$prop])"
       ) // ""
     ;

      {
        word:          seasonFile("word-file"),
	reading:       seasonFile("reading-file"),
	readingInsert: ( .["reading-page"] // "" ),
	preAnaphora:   seasonFile("pre-anaphora-file"),
	anaphora:      ( "Anaphora/\( .["anaphora-file"] )" ),
	output:        ( .output )
      }
    | to_entries
    | map( "\( .key )=\( .value | @sh )" )
    | join( " " )
  ' "${jsonInput}" 
}

rc='0'
echo '::group::Retrieve PDF files' >&"${fdLog}"
echo "$(date): Retrieving liturgy files from ${rclone_source}" >&"${fdLog}"
(
  exec {fdErr}>&2
  liturgy_assignments \
  | while read -r line ; do
      eval ${line}
      echo "${word}"
      echo "${reading}"
      echo "${preAnaphora}"
      echo "${anaphora}"
    done \
  | grep -v '^$' \
  | sort \
  | uniq \
  | rclone -v --error-on-no-transfer --files-from-raw - copy "${rclone_source}" "${tempDir}" 2> >(
      (
        grep -v 'Config file .* not found - using defaults$' | grep -v '(too short) - ignoring$'
      ) >&"${fdErr}"
    )
)
echo '::endgroup::' >&"${fdLog}"

echo "$(date): Combining files" >&"${fdLog}"
(
  liturgy_assignments \
  | while read -r line ; do
     eval ${line}

     rc='0'

     rm -f "${workDir}"/*
     cp "${tempDir}/${word}" "${workDir}/word.pdf"
     [ -n "${reading}" ] && cp "${tempDir}/${reading}" "${workDir}/reading.pdf"
     [ -n "${preAnaphora}" ] && cp "${tempDir}/${preAnaphora}" "${workDir}/preAnaphora.pdf"
     cp "${tempDir}/${anaphora}" "${workDir}/anaphora.pdf"

     handles=(
       "W=${workDir}/word.pdf"
       $( [ -n "${reading}" ] && echo "R=${workDir}/reading.pdf" )
       $( [ -n "${preAnaphora}" ] && echo "P=${workDir}/preAnaphora.pdf" )
       "A=${workDir}/anaphora.pdf"
     )

     catOptions=(
       $(
         if [ -n "${readingInsert}" ]; then
           echo "W1-$(( readingInsert ))"
	   echo 'R'
           echo "W$(( readingInsert +1 ))-end"
         else
           echo 'W'
         fi
       )
       $(
         if [ -n "${preAnaphora}" ]; then
	   echo 'P'
         fi
       )
       'A'
     )

     echo "::group::Creating ${output}" >&"${fdLog}"

     (
       function offsetBookmarks {
         local pdf="$1"
	 local offset="$2"

           pdftk "${pdf}" dump_data \
         | grep '^Bookmark' \
         | awk -v offset="${offset}" '
             /BookmarkPageNumber:/ {
               print $1, ( $2 + offset )
               next
             }

             {
               print $0
             }
           '
       }

       declare -A pageCounts
       pageCounts[reading]=0
       pageCounts[preAnaphora]=0
       for pdfFile in "${workDir}"/*.pdf; do
         pdfName="$( basename "${pdfFile}" | sed -e 's/.pdf$//' )"
         pageCounts[${pdfName}]="$(
           pdftk "${pdfFile}" dump_data | sed --quiet '/^NumberOfPages:/ { s/.*: // ; p }'
         )"
       done

       for subscript in ${!pageCounts[*]}; do
         echo "$(date): PDF of ${subscript} has ${pageCounts[$subscript]} pages."
       done >&"${fdLog}"

       pdftk "${workDir}/word.pdf" dump_data | grep -E '^Info|Bookmark'
       if [ -n "${preAnaphora}" ]; then
         offsetBookmarks "${workDir}/preAnaphora.pdf" $(( pageCounts[word] + pageCounts[reading] ))
       fi
       offsetBookmarks "${workDir}/anaphora.pdf" $(( pageCounts[word] + pageCounts[reading] + pageCounts[preAnaphora] ))
     ) > "${workDir}/meta.txt"

     tempCat="${workDir}/cat.pdf"
     pdftk "${handles[@]}" cat "${catOptions[@]}" output "${tempCat}" || rc="$?"
     [[ "${rc}" != 0 ]] && exit "${rc}"

     (
       echo "$(date): Metadata updates for ${output}:"
       cat -n "${workDir}/meta.txt"
       echo
     ) >&"${fdLog}"

     pdftk "${tempCat}" update_info "${workDir}/meta.txt" output "${output}"
     rc="$?"
     [[ "${rc}" != 0 ]] && exit "${rc}"

     (
       for x in "${output}" ; do
         echo "$(date): New metadata from ${x}"
         pdftk "${x}" dump_data | grep -E '^Info|Bookmark' | cat -n
	 echo
       done
       echo
     ) >&"${fdLog}"

     echo '::endgroup::'
   done
) || rc="$?"
rm -r "${tempDir}" "${workDir}"
exit "${rc}"
