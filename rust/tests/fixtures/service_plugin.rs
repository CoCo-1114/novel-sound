//! Deterministic signed-ZIP smoke-test guest. It has no network imports.

const ID: &str = env!("FQ_SERVICE_FIXTURE_ID");
const BUFFER_SIZE: usize = 8192;
static mut INPUT: [u8; BUFFER_SIZE] = [0; BUFFER_SIZE];
static mut OUTPUT: [u8; BUFFER_SIZE] = [0; BUFFER_SIZE];

#[no_mangle]
pub extern "C" fn novel_alloc(size: usize) -> *mut u8 {
    if size <= BUFFER_SIZE {
        core::ptr::addr_of_mut!(INPUT).cast()
    } else {
        core::ptr::null_mut()
    }
}

#[no_mangle]
pub extern "C" fn novel_free(_ptr: *mut u8, _size: usize) {}

#[no_mangle]
pub unsafe extern "C" fn novel_request(ptr: *const u8, len: usize) -> u64 {
    let request = std::str::from_utf8(core::slice::from_raw_parts(ptr, len)).unwrap();
    let (status, body) = if request.contains(r#""path":"/v1/meta""#) {
        (200_u32, format!(r#"{{"sourceId":"{ID}","apiVersion":1}}"#))
    } else if request.contains(r#""query":"trap=1""#) {
        core::arch::wasm32::unreachable()
    } else if request.contains(r#""query":"error=1""#) {
        (
            422,
            format!(r#"{{"sourceId":"{ID}","error":"fixture rejection"}}"#),
        )
    } else {
        (200, format!(r#"{{"sourceId":"{ID}","items":[]}}"#))
    };
    let destination = core::ptr::addr_of_mut!(OUTPUT).cast::<u8>();
    core::ptr::copy_nonoverlapping(status.to_be_bytes().as_ptr(), destination, 4);
    core::ptr::copy_nonoverlapping(body.as_ptr(), destination.add(4), body.len());
    ((destination as u64) << 32) | (body.len() + 4) as u64
}
