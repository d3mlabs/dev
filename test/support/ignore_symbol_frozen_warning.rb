# typed: false
# frozen_string_literal: true

module IgnoreSymbolFrozenWarning
  def warn(message, category: nil, **kwargs)
    return if message.include?("will be frozen in the future")

    super
  end
end
