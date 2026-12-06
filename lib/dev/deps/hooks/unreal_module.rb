# typed: strict
# frozen_string_literal: true

require "pathname"
# Required here (not just in lib/dev.rb) because consumer dependencies.rb
# files reach this hook through `require "dev/deps"` alone — the lib half
# loads without the Dev module root in lib/dev.rb.
require "sorbet-runtime"
require_relative "../dependency"

module Dev
  module Deps
    module Hooks
      # Post-install hook that generates a thin UnrealBuildTool .Build.cs wrapper
      # around fetched source, making it compilable as a UE module.
      #
      # The `post_install:` keyword that ran it is retired (dev#841): the
      # DSL still reads it one release with a deprecation note, and a
      # project writes the wrapper from a dev.yml target's `builder:`
      # instead — the hook stays callable from such a script:
      #   cmake "googletest", github: "google/googletest",
      #         tag: "v1.17.0", cmake_targets: ["gtest", "gmock"],
      #         post_install: Dev::Deps::Hooks::UnrealModule   # retired spelling
      module UnrealModule
        class << self
          extend T::Sig

          # @param dep  [Dependency] the resolved dependency
          # @param root [Pathname]   project root
          sig { params(dep: Dependency, root: Pathname).void }
          def call(dep, root)
            src_dir = root / "build" / "_deps" / "#{dep.name}-src"
            return unless src_dir.directory?

            module_name = to_module_name(dep.name)
            build_cs = src_dir / "#{module_name}.Build.cs"
            return if build_cs.exist?

            File.write(build_cs, generate_build_cs(module_name, dep))
          end

          # Convert a dependency name like "googletest" to a PascalCase UE module name.
          #
          # @param name [String]
          # @return [String]
          sig { params(name: String).returns(String) }
          def to_module_name(name)
            name.gsub(/[^a-zA-Z0-9]/, " ").split.map(&:capitalize).join
          end

          # Generate a .Build.cs that exposes the dep's source as a UE module.
          #
          # @param module_name [String]  PascalCase module name
          # @param dep         [Dependency]
          # @return [String]
          sig { params(module_name: String, dep: Dependency).returns(String) }
          def generate_build_cs(module_name, dep)
            public_includes = dep.metadata["public_includes"] || ["."]
            includes_lines = public_includes.map { |inc| "            \"#{inc}\"" }.join(",\n")

            <<~CS
              using UnrealBuildTool;

              public class #{module_name} : ModuleRules
              {
                  public #{module_name}(ReadOnlyTargetRules Target) : base(Target)
                  {
                      Type = ModuleType.External;
                      PublicIncludePaths.AddRange(new string[] {
              #{includes_lines}
                      });
                  }
              }
            CS
          end
        end
      end
    end
  end
end
