file(GLOB_RECURSE headers RELATIVE "${core}" "${core}/*.hpp" "${core}/*.h")
list(FILTER headers EXCLUDE REGEX "^ThirdParty/")
list(SORT headers)
set(layout "")
foreach(header IN LISTS headers)
    file(SHA256 "${core}/${header}" digest)
    string(APPEND layout "${header}:${digest}\n")
endforeach()
string(SHA256 signature "${layout}")
get_filename_component(output_directory "${output}" DIRECTORY)
file(MAKE_DIRECTORY "${output_directory}")
# file(CONFIGURE) preserves the timestamp on identical content. The linker
# rejects any stale object that was compiled with a different model signature.
file(CONFIGURE OUTPUT "${output}" CONTENT
    "#pragma once\n#pragma detect_mismatch(\"CatLiveModel\", \"@signature@\")\n" @ONLY)
