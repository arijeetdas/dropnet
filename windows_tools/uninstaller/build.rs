fn main() {
    #[cfg(windows)]
    {
        let mut res = winres::WindowsResource::new();
        res.set_icon("../../windows/runner/resources/app_icon.ico");
        res.set("ProductName", "Uninstaller");
        res.set("FileDescription", "DropNet Uninstaller");
        res.set("CompanyName", "Arijeet Das");
        res.set("LegalCopyright", "Copyright (C) 2026 Arijeet Das");
        res.compile().expect("failed to compile Windows resources for Uninstaller");
    }
}
