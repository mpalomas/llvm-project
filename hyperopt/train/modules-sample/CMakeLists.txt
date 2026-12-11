# Generated C++20 named-modules project used as PGO/BOLT training data.
#
# Exercises: clang-scan-deps (P1689 dependency scanning driven by CMake),
# BMI precompilation, module imports, template-heavy code generation and
# a final link. The module graph is a shallow DAG: module i imports (i-1)/2
# and (i-1)/3; main imports the last module.
cmake_minimum_required(VERSION 3.28)
project(hyperopt_modules_sample LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

set(HYPEROPT_SAMPLE_MODULES 64 CACHE STRING "Number of generated module interface units")
if(HYPEROPT_SAMPLE_MODULES LESS 2)
  message(FATAL_ERROR "HYPEROPT_SAMPLE_MODULES must be >= 2")
endif()

set(gen "${CMAKE_CURRENT_BINARY_DIR}/gen")
file(MAKE_DIRECTORY "${gen}")

set(module_sources "")
set(impl_sources "")
math(EXPR last "${HYPEROPT_SAMPLE_MODULES} - 1")
foreach(i RANGE 0 ${last})
  set(imports "")
  set(calls "")
  if(i GREATER 0)
    # Shallow DAG (depth ~log2(N)) so the build parallelizes like a real project.
    math(EXPR dep_a "(${i} - 1) / 2")
    math(EXPR dep_b "(${i} - 1) / 3")
    string(APPEND imports "import hy.m${dep_a};\n")
    string(APPEND calls "  acc += hy::m${dep_a}::work(seed + 1) % 7;\n")
    if(NOT dep_b EQUAL dep_a)
      string(APPEND imports "import hy.m${dep_b};\n")
      string(APPEND calls "  acc ^= hy::m${dep_b}::work(seed + 2) % 11;\n")
    endif()
  endif()
  file(CONFIGURE OUTPUT "${gen}/m${i}.cppm" @ONLY CONTENT [[
module;
#include <algorithm>
#include <functional>
#include <map>
#include <memory>
#include <numeric>
#include <optional>
#include <string>
#include <string_view>
#include <type_traits>
#include <unordered_map>
#include <variant>
#include <vector>
export module hy.m@i@;
@imports@
export namespace hy::m@i@ {
template <typename T>
struct Box {
  std::vector<T> items;
  std::map<std::string, T> index;
  std::unordered_map<T, std::size_t> counts;
  void add(std::string name, T v) {
    index.emplace(std::move(name), v);
    ++counts[v];
    items.push_back(std::move(v));
  }
  T sum() const { return std::accumulate(items.begin(), items.end(), T{}); }
  std::optional<T> find(std::string_view n) const {
    auto it = index.find(std::string(n));
    if (it == index.end())
      return std::nullopt;
    return it->second;
  }
};

using Value = std::variant<int, long, double, std::string>;
std::string describe(const Value &v);

struct Node {
  std::string name;
  std::vector<std::unique_ptr<Node>> children;
  std::function<long(long)> fn;
};

inline long work(long seed) {
  Box<long> b;
  for (long k = 0; k < 64; ++k)
    b.add(std::to_string(k + seed), k * seed);
  std::vector<long> v(b.items);
  std::sort(v.begin(), v.end(), std::greater<>());
  long acc = b.sum() + v.front() + b.find("7").value_or(@i@);
@calls@  return acc;
}
} // namespace hy::m@i@
]])
  file(CONFIGURE OUTPUT "${gen}/m${i}.cpp" @ONLY CONTENT [[
module;
#include <string>
#include <type_traits>
#include <variant>
module hy.m@i@;
namespace hy::m@i@ {
std::string describe(const Value &v) {
  return std::visit(
      [](const auto &x) -> std::string {
        using X = std::decay_t<decltype(x)>;
        if constexpr (std::is_same_v<X, std::string>)
          return x + "@i@";
        else
          return std::to_string(x);
      },
      v);
}
} // namespace hy::m@i@
]])
  list(APPEND module_sources "${gen}/m${i}.cppm")
  list(APPEND impl_sources "${gen}/m${i}.cpp")
endforeach()

file(CONFIGURE OUTPUT "${gen}/main.cpp" @ONLY CONTENT [[
#include <cstdio>
import hy.m@last@;
int main(int argc, char **) {
  std::printf("%ld %s\n", hy::m@last@::work(argc),
              hy::m@last@::describe(hy::m@last@::Value{argc}).c_str());
  return 0;
}
]])

add_executable(hy_modules_sample "${gen}/main.cpp" ${impl_sources})
target_sources(hy_modules_sample
  PUBLIC FILE_SET CXX_MODULES BASE_DIRS "${gen}" FILES ${module_sources})
