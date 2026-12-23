# Intentional panic-freedom bug fixture for automated VCGen + gap reports.

module VCGenBugs
  # Off-by-one slice read: allows i == s.size, which panics with IndexError.
  def self.off_by_one_read(s : Bytes, i : Int32) : UInt8
    if i >= 0 && i <= s.size
      s[i]
    else
      0_u8
    end
  end

  # Checked signed 32-bit overflow: panics with OverflowError when a == Int32::MAX.
  def self.checked_inc(a : Int32) : Int32
    a + 1
  end
end
