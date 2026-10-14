# frozen_string_literal: true
require_relative '../compiler/class_loader'
module SignatureLoadGC
  def install(...)
    GC.stress = true
    super
  ensure
    GC.stress = false
  end
end
Tumbler::ClassLoader.singleton_class.prepend(SignatureLoadGC)
require_relative 'signature_verify'
