#pragma once
#include <juce_core/juce_core.h>
#include <initializer_list>

namespace bronze
{
inline juce::var record(std::initializer_list<std::pair<const char*, juce::var>> fields)
{
    auto result = std::make_unique<juce::DynamicObject>();
    for (const auto& [key, value] : fields)
        result->setProperty(juce::Identifier(key), value);
    return juce::var(result.release());
}
}
