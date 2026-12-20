#ifndef ABSL_STRINGS_MATCH_H_
#define ABSL_STRINGS_MATCH_H_

#include "absl/strings/string_view.h"

namespace lab_aec_absl {

inline bool StartsWith(lab_aec_absl::string_view text, lab_aec_absl::string_view prefix) {
  return text.size() >= prefix.size() &&
         text.compare(0, prefix.size(), prefix) == 0;
}

inline bool EndsWith(lab_aec_absl::string_view text, lab_aec_absl::string_view suffix) {
  return text.size() >= suffix.size() &&
         text.compare(text.size() - suffix.size(), suffix.size(), suffix) == 0;
}

}  // namespace lab_aec_absl

#endif  // ABSL_STRINGS_MATCH_H_