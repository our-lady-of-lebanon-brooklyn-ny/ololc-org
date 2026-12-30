#!/bin/bash
#
# Create PDF files which show the different parts of a Divine Liturgy.
#
# This takes PDF files containing the rite for a liturgy of the word, a reading,
# and an anaphora; and it combines them into one.  For instance, we might be
# celebrating the fifth Sunday of Pentecost.  We'll take the PDF for
# the Sunday A or B liturgy of the word; we'll take a PDF that has the English
# and Arabic readings for the 5th Sunday of Pentecost; and we might be praying
# the Anaphora of th Twelve Apostles.  So we'll take that PDF.  All of those Get
# combined into one "sunday.pdf".
#
# The bookmarks and titles are adjusted so that the combined PDF has the title
# of the liturgy (e.g. Pentecost Sunday A) and the bookmarks open to the correct
# page.
#
# Input to this script should be a series of JSON objects.  One per combined file.
#
# E.g.
#
# {
#   "season": "Season 1 The Glorious Birth of Our Lord",
#   "word-file": "Annunciation to Mary.pdf",
#   "readings-page": 5,
#   "reading-file": 5,
#   "pre-anaphora-file": "rite.pdf",
#   "anaphora-file": "Anaphora pack St. James.pdf",
#   "output": "static/test.pdf"
# }
#
# Each PDF file that is created gets written to the given "output" file.
#


# Instruct bash to be strict about error checking.
set -o errexit  # stop if an error happens
set -o nounset  # stop if an undefined variable is referenced
set -o pipefail # stop if any command within a pipe fails
set -o posix    # extra error checking

# We will log to stderr.  Get a copy of the stderr file descriptor.
# This will let us write logs even when we redirect stdout or stderr within the script
# for other purposes.
if [ -z "${fdLog:-}" ]; then
  exec {fdLog}>&2
fi
declare -r -x fdLog

rclone_source="${RCLONE_CONNECTION:-b2}:ololc-bucket/website/liturgy"
tempDir="$(mktemp -d)"
workDir="$(mktemp -d)"
jsonInput="$(mktemp)"

# Read the JSON input and store it in a temporary file.
# This lets us iterate through the input as many times as needed.
#
jq . >"${jsonInput}"

# Function that makes bash assignment statements from each JSON input object.
#
# The assignments for one PDF are written in one line.  So just iterate over
# each line to see what to do about one file at a time.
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
# To start the work, we first download whatever PDF files we will be reading.
# All the PDFs that we will examine are downloaded at once into a temporary
# directory.  This lets us download, say, one anaphora and use it in a few
# output PDFs.
echo "$(date): Retrieving liturgy files from ${rclone_source}" >&"${fdLog}"
(
  exec {fdErr}>&2

  (
    # Iterate over the input JSON.  Print out the files which will be needed.
    # Some files are optional and so we may get blank lines written out.
    # We filter the blank lines using grep and then use sort/uniq to remove
    # any duplicates.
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
    | uniq
  ) | (
    # The line of files gets sent into rclone.  All the files are downloaded into
    # our temprary directory, with paths and filenames intact.
    rclone -v --error-on-no-transfer --files-from-raw - copy "${rclone_source}" "${tempDir}" 2> >(
      (
        # rclone can print out two annoying messages that can be ignored.  We delete those
	# from the log so they don't confuse the reader.
        grep -v 'Config file .* not found - using defaults$' | grep -v '(too short) - ignoring$'
      ) >&"${fdErr}"
    )
  )
)
echo '::endgroup::' >&"${fdLog}"

echo "$(date): Combining files" >&"${fdLog}"

# Now that we have local copies of all the source PDF files, we will
# combine those files in different ways to create the output PDFs.
#
(
  # Go through our JSON again, reading the names of the files and other Info
  # that is needed to create an output PDF.
  liturgy_assignments \
  | while read -r line ; do
     eval ${line}

     rc='0'

     # Clear out any files that were left over from a previous loop iteration.
     rm -f "${workDir}"/*

     # The program, pdftk, that we use to manipulate the PDFs has trouble with spaces and
     # other special characters in file and directory names.  So we start out by copying
     # the long filenames ("Season 4 Glorious Pentecost/Sunday A.pdf") into short named files
     # (such as "word.pdf").
     cp "${tempDir}/${word}" "${workDir}/word.pdf"
     [ -n "${reading}" ] && cp "${tempDir}/${reading}" "${workDir}/reading.pdf"
     [ -n "${preAnaphora}" ] && cp "${tempDir}/${preAnaphora}" "${workDir}/preAnaphora.pdf"
     cp "${tempDir}/${anaphora}" "${workDir}/anaphora.pdf"

     # pdftk uses single letters (handles) in its arguments.
     # We use "W" for the liturgy of the word, "R" for the reading (if one is given),
     # "P" for any insert that goes after the homily and before the creed, "A" for the
     # anaphora.
     handles=(
       "W=${workDir}/word.pdf"
       $( [ -n "${reading}" ] && echo "R=${workDir}/reading.pdf" )
       $( [ -n "${preAnaphora}" ] && echo "P=${workDir}/preAnaphora.pdf" )
       "A=${workDir}/anaphora.pdf"
     )

     # Determine the desired concatenation order.
     catOptions=(
       $(
         if [ -n "${readingInsert}" ]; then
           # The reading pages, if any, go in the middle of the liturgy of the word.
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

     # pdftk kindly uses the title of its first file as the title of the output.
     # It also offsets the bookmarks so that the bookmarks in the anaphora are, for instance,
     # shifted to take into account the pages inserted for the liturgy of the word.
     #
     # However: pdftk doesn't adjust the bookmarks when we insert a reading into the middle
     # of the liturgy of the word.  When we have a complex insertion like this, it just drops
     # all bookmarks.  So, we just set the bookmarks by hand.
     #
     (
       # This function will take a PDF file and an offset, e.g. "5".
       # It will list all the bookmarks in that file and move them over by the
       # given number of pages.
       function offsetBookmarks {
         local pdf="$1"
	 local offset="$2"

	 # Use pdftk to print out all the metadata of a PDF.
	 # Find the Bookmark metadata.
	 # Add an offset to the page numbers .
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

       # We start the bookmark shifting by looking at each PDF and finding how many
       # pages it has.  All this goes into the pageCounts array.
       declare -A pageCounts
       pageCounts[reading]=0
       pageCounts[preAnaphora]=0
       for pdfFile in "${workDir}"/*.pdf; do
         pdfName="$( basename "${pdfFile}" | sed -e 's/.pdf$//' )"
         pageCounts[${pdfName}]="$(
           pdftk "${pdfFile}" dump_data | sed --quiet '/^NumberOfPages:/ { s/.*: // ; p }'
         )"
       done

       # Log the page counts that we determined for this set of PDFs.
       for subscript in ${!pageCounts[*]}; do
         echo "$(date): PDF of ${subscript} has ${pageCounts[$subscript]} pages."
       done >&"${fdLog}"

       # Our new metadata will be the title and bookmarks that are in the
       # word PDF.
       pdftk "${workDir}/word.pdf" dump_data | grep -E '^Info|Bookmark'

       # Then we'll add any bookmarks in the pre anaphora file.
       # These book marks are shifted over by the word and reading page counts.
       if [ -n "${preAnaphora}" ]; then
         offsetBookmarks "${workDir}/preAnaphora.pdf" $(( pageCounts[word] + pageCounts[reading] ))
       fi

       # Finally we add any bookmarks of the anaphora.  WIth its adjustment.
       offsetBookmarks "${workDir}/anaphora.pdf" $(( pageCounts[word] + pageCounts[reading] + pageCounts[preAnaphora] ))

       # We aren't handling the case where the reading file has some bookmarks, or the
       # word file has bookmarks that would appear after the reading.  If need be, we can revisit
       # this code here and take that into account.
     ) > "${workDir}/meta.txt"

     # Use pdftk to concatenate the source PDF files in the proper order.
     tempCat="${workDir}/cat.pdf"
     pdftk "${handles[@]}" cat "${catOptions[@]}" output "${tempCat}" || rc="$?"
     [[ "${rc}" != 0 ]] && exit "${rc}"

     (
       echo "$(date): Metadata updates for ${output}:"
       cat -n "${workDir}/meta.txt"
       echo
     ) >&"${fdLog}"

     # Replace the title and bookmarks that pdftk wrote (if any) with our own.
     # In doing this, we write the new file into the desired output file location.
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

# All done.  We have now created the output files.
# Remove the temporary directories from the disk.
rm -r "${tempDir}" "${workDir}"
exit "${rc}"
