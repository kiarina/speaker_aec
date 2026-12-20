#ifndef ABSL_TYPES_OPTIONAL_H_
#define ABSL_TYPES_OPTIONAL_H_

#include <optional>

namespace lab_aec_absl {
template <typename T>
using optional = std::optional<T>;
using nullopt_t = std::nullopt_t;
using std::nullopt;
using std::in_place;
using std::in_place_t;
}  // namespace lab_aec_absl

#endif  // ABSL_TYPES_OPTIONAL_H_